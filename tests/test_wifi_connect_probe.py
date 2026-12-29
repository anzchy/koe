import asyncio
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'getseed-cli'))
from getseed import build_frame
import wifi_connect_probe as W
from wifi_connect_probe import candidates, try_passwords, run, SSID
from wifi_hotspot_probe import HotspotCard, ON, OFF


class FakeNet:
    """记录加入尝试；只有 secret 密码能在 GetSeed 上拿到卡网段地址。"""
    def __init__(self, secret, origin='home'):
        self.secret, self.origin = secret, origin
        self.joined, self.ip = [], None

    async def wifi_interface(self):
        return 'en0'

    async def current_ssid(self, iface):
        return self.origin

    async def join(self, iface, ssid, pwd):
        self.joined.append((ssid, pwd))
        if ssid == SSID and pwd == self.secret:
            self.ip = '192.168.0.2'
        else:
            self.ip = '10.0.0.5' if ssid != SSID else None
        return (0, 'ok', '') if (ssid != SSID or pwd == self.secret) else (1, '', 'Failed to join')

    async def client_ip(self, iface):
        return self.ip


class FakeCard(HotspotCard):
    def __init__(self, open_ok=True):
        super().__init__(verbose=False)
        self.open_ok, self.writes, self.closed = open_ok, [], False
        self.client = self

    async def connect(self):
        self.authed = True

    async def close(self):
        self.authed, self.closed = False, True

    async def write_gatt_char(self, channel, wire, response):
        cmd, size = struct.unpack_from('<HH', wire, 4)
        body = bytes(wire[8:8 + size])
        self.writes.append((cmd, body))
        reply = body if (body == ON and self.open_ok) or body == OFF else b'\x00'
        self._on_notify(None, build_frame(cmd, reply))


def go(card, net, pwds, settle=0.02):
    return asyncio.run(run(card, net, pwds, open_timeout=0.1,
                           say=lambda *_: None))


class ConnectProbeTests(unittest.TestCase):
    def test_candidates_are_valid_wpa2_and_deduped(self):
        pwds = candidates(mac='5c:8e:8b:ac:ee:ab', sn='GET26CACEEAB', extra=['short', '12345678', 'exTraPass'])
        self.assertTrue(all(8 <= len(p) <= 63 for p in pwds))
        self.assertEqual(len(pwds), len(set(pwds)))
        self.assertIn('GET26CACEEAB', pwds)
        self.assertIn('5c8e8baceeab', pwds)
        self.assertIn('exTraPass', pwds)
        self.assertNotIn('short', pwds)

    def test_hit_stops_early_and_opens_then_closes(self):
        net, card = FakeNet(secret='GET26CACEEAB'), FakeCard()
        found = go(card, net, ['12345678', 'GET26CACEEAB', 'unused'])
        self.assertEqual(found, 'GET26CACEEAB')
        self.assertNotIn((SSID, 'unused'), net.joined)
        self.assertEqual(card.writes[0], (0x0140, ON))
        self.assertEqual(card.writes[-1], (0x0140, OFF))
        self.assertTrue(card.closed)

    def test_miss_returns_none_and_still_restores_and_closes(self):
        net, card = FakeNet(secret='rightpass', origin='home'), FakeCard()
        found = go(card, net, ['12345678', '88888888'])
        self.assertIsNone(found)
        self.assertEqual(net.joined[-1], ('home', ''))  # 恢复原网络
        self.assertEqual(card.writes[-1], (0x0140, OFF))
        self.assertTrue(card.closed)

    def test_open_failure_skips_password_attempts(self):
        net, card = FakeNet(secret='x'), FakeCard(open_ok=False)
        found = go(card, net, ['12345678'])
        self.assertIsNone(found)
        self.assertNotIn((SSID, '12345678'), net.joined)
        self.assertTrue(card.closed)

    def test_wrong_network_ip_not_accepted(self):
        async def scenario():
            net = FakeNet(secret='never')
            return await try_passwords(net, 'en0', ['12345678'], settle=0.02, say=lambda *_: None)
        self.assertIsNone(asyncio.run(scenario()))


if __name__ == '__main__':
    unittest.main()
