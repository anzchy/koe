import asyncio
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'getseed-cli'))
from getseed import build_frame
from validation import ogg_crc, ValidationError
import wifi_download_probe as D
from wifi_download_probe import (build_request, receive, download_over_wifi,
                                 DownloadCard, run, MAGIC, T_SIZE, T_DATA, T_DONE)
from wifi_hotspot_probe import ON, OFF
from wifi_connect_probe import SSID


def make_ogg(payload=b'opusdata-chunk'):
    """最小合法单页 Ogg（BOS+EOS），供 validate_ogg 通过。"""
    seg = len(payload)
    page = bytearray(b'OggS') + bytes([0, 0x06]) + struct.pack('<q', 480) \
        + struct.pack('<I', 0xcafe) + struct.pack('<I', 0) + bytes(4) \
        + bytes([1, seg]) + payload
    page[22:26] = struct.pack('<I', ogg_crc(bytes(page[:22]) + b'\0\0\0\0' + bytes(page[26:])))
    return bytes(page)


def wire(name, data):
    """卡端应答字节流：size → 两个 data 块 → done。"""
    mid = len(data) // 2
    out = MAGIC + struct.pack('<III', T_SIZE, 4, 0) + struct.pack('<I', len(data))
    for chunk in (data[:mid], data[mid:]):
        out += MAGIC + struct.pack('<III', T_DATA, len(chunk), 0) + chunk
    return out + MAGIC + struct.pack('<III', T_DONE, 0, 0)


class MemReader:
    def __init__(self, data): self.data, self.i = data, 0
    async def readexactly(self, n):
        if self.i + n > len(self.data):
            raise asyncio.IncompleteReadError(self.data[self.i:], n)
        b = self.data[self.i:self.i + n]; self.i += n; return b


class MemWriter:
    def __init__(self): self.buf, self.closed = bytearray(), False
    def write(self, b): self.buf += b
    async def drain(self): pass
    def close(self): self.closed = True
    async def wait_closed(self): pass


class FakeNet:
    def __init__(self, ogg, origin='home'):
        self.ogg, self.origin, self.joined = ogg, origin, []
        self.ip = None
    async def wifi_interface(self): return 'en0'
    async def current_ssid(self, iface): return self.origin
    async def join(self, iface, ssid, pwd):
        self.joined.append((ssid, pwd))
        self.ip = '192.168.0.2' if ssid == SSID else '10.0.0.5'
        return (0, 'ok', '')
    async def client_ip(self, iface): return self.ip
    async def opener(self, host, port):
        self.writer = MemWriter()
        return MemReader(wire('x', self.ogg)), self.writer


class FakeCard(DownloadCard):
    def __init__(self, ogg, rows, open_ok=True):
        super().__init__(verbose=False)
        self.ogg, self.rows, self.open_ok = ogg, rows, open_ok
        self.writes, self.closed, self.do_auth = [], False, False
        self.client = self
    async def connect(self): self.authed = True
    async def close(self): self.authed, self.closed = False, True
    async def get_list(self, expected_count=None):
        if expected_count != len(self.rows):
            raise ValidationError('count')
        return [dict(index=str(i + 1), name=n, time='t', size=s)
                for i, (n, s) in enumerate(self.rows)]
    async def download(self, name, expected_size=None, **k):
        return self.ogg
    async def write_gatt_char(self, channel, wire, response):
        cmd, size = struct.unpack_from('<HH', wire, 4)
        body = bytes(wire[8:8 + size]); self.writes.append((cmd, body))
        reply = body if (body == ON and self.open_ok) or body == OFF else b'\x00'
        self._on_notify(None, build_frame(cmd, reply))


def go(card, net, **kw):
    return asyncio.run(run(card, net, say=lambda *_: None, open_timeout=0.2, settle=0, dhcp_poll=0, **kw))


class WifiProtocolTests(unittest.TestCase):
    def test_request_frame_matches_capture_layout(self):
        f = build_request('a.ogg', offset=42480)
        self.assertEqual(f[:16].hex(), 'fcfcfcfc' + '01000000' + '05000000' + 'f0a50000')
        self.assertEqual(f[16:], b'a.ogg')

    def test_receive_reassembles_in_order(self):
        data = b'0123456789abcdef'
        size, got = asyncio.run(receive(MemReader(wire('x', data))))
        self.assertEqual((size, got), (len(data), data))

    def test_receive_rejects_bad_magic(self):
        bad = b'\x00\x00\x00\x00' + struct.pack('<III', T_DONE, 0, 0)
        with self.assertRaises(ValidationError):
            asyncio.run(receive(MemReader(bad)))

    def test_download_over_wifi_size_mismatch(self):
        async def opener(h, p):
            w = wire('x', b'xxxxxxxx')
            w = w.replace(struct.pack('<I', 8), struct.pack('<I', 999), 1)  # lie about size
            return MemReader(w), MemWriter()
        with self.assertRaises(ValidationError):
            asyncio.run(download_over_wifi('x', opener=opener))


class RealNetWiringTests(unittest.TestCase):
    def test_realnet_exposes_callable_tcp_opener(self):
        import asyncio as _a
        from wifi_connect_probe import RealNet
        self.assertTrue(callable(RealNet.opener))
        self.assertIs(RealNet().opener, _a.open_connection)


class DownloadRunTests(unittest.TestCase):
    def test_match_passes_and_restores_and_closes_hotspot(self):
        ogg = make_ogg()
        net = FakeNet(ogg)
        card = FakeCard(ogg, rows=[('rec.ogg', len(ogg))])
        result, _ = go(card, net, expected_count=1)
        self.assertTrue(result['ok'])
        self.assertTrue(result['match'])
        self.assertEqual(result['ble_sha256'], result['wifi_sha256'])
        self.assertEqual(card.writes[0], (0x0140, ON))
        self.assertEqual(card.writes[-1], (0x0140, OFF))
        self.assertEqual(net.joined[-1], ('home', ''))
        self.assertTrue(card.closed)

    def test_mismatch_is_flagged(self):
        ogg = make_ogg(b'wifi-side-data!')
        net = FakeNet(ogg)
        card = FakeCard(make_ogg(b'ble-side-data!!'), rows=[('rec.ogg', len(ogg))])
        result, _ = go(card, net, expected_count=1)
        self.assertFalse(result['ok'])
        self.assertFalse(result['match'])
        self.assertEqual(card.writes[-1], (0x0140, OFF))  # 仍关热点

    def test_no_ble_compare_only_validates_wifi(self):
        ogg = make_ogg()
        net = FakeNet(ogg)
        card = FakeCard(b'unused', rows=[('rec.ogg', len(ogg))])
        result, _ = go(card, net, expected_count=1, ble_compare=False)
        self.assertTrue(result['ok'])
        self.assertNotIn('match', result)
        self.assertIsNone(result['ble_sha256'] if 'ble_sha256' in result else None)

    def test_ambiguous_without_name_errors_before_hotspot(self):
        ogg = make_ogg()
        net = FakeNet(ogg)
        card = FakeCard(ogg, rows=[('a.ogg', len(ogg)), ('b.ogg', len(ogg))])
        with self.assertRaises(ValidationError):
            go(card, net, expected_count=2)
        self.assertNotIn((0x0140, ON), card.writes)  # 没开热点
        self.assertTrue(card.closed)

    def test_corrupt_wifi_ogg_rejected(self):
        good = make_ogg()
        net = FakeNet(good[:-3] + b'\x00\x00\x00')  # 破坏尾部
        card = FakeCard(good, rows=[('rec.ogg', len(good))])
        with self.assertRaises(ValidationError):
            go(card, net, expected_count=1)
        self.assertEqual(card.writes[-1], (0x0140, OFF))  # 仍关热点
        self.assertTrue(card.closed)


if __name__ == '__main__':
    unittest.main()
