import asyncio
from pathlib import Path
import struct
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'getseed-cli'))
from getseed import build_frame
from validation import ValidationError
from wifi_hotspot_probe import HotspotCard, OFF, ON, run


class FakeCard(HotspotCard):
    """In-memory transport; replies maps a sent body to the card's reply body."""
    def __init__(self, replies):
        super().__init__(verbose=False)
        self.replies, self.writes, self.closed = replies, [], False
        self.client = self

    async def connect(self):
        self.authed = True

    async def close(self):
        self.authed, self.closed = False, True

    async def write_gatt_char(self, channel, wire, response):
        cmd, size = struct.unpack_from('<HH', wire, 4)
        body = bytes(wire[8:8 + size])
        self.writes.append((cmd, body))
        if body in self.replies:
            self._on_notify(None, build_frame(cmd, self.replies[body]))


def go(card, hold=0, say=lambda *_: None):
    return asyncio.run(run(card, hold, say, open_timeout=.1, close_timeout=.1))


class HotspotProbeTests(unittest.TestCase):
    def test_exact_captured_wire_bytes(self):
        self.assertEqual(build_frame(0x0140, ON)[:9].hex(), 'fcfcfcfc4001010001')

    def test_only_opens_then_closes(self):
        card = FakeCard({ON: ON, OFF: OFF})
        self.assertTrue(go(card))
        self.assertEqual(card.writes, [(0x0140, ON), (0x0140, OFF)])
        self.assertTrue(card.closed)

    def test_open_refused_or_silent_still_closes(self):
        for replies in ({ON: OFF, OFF: OFF}, {OFF: OFF}):
            card = FakeCard(replies)
            self.assertFalse(go(card))
            self.assertEqual(card.writes[-1], (0x0140, OFF))
            self.assertTrue(card.closed)

    def test_unconfirmed_close_retries_and_fails(self):
        card, said = FakeCard({ON: ON}), []
        self.assertFalse(go(card, say=said.append))
        self.assertEqual(card.writes.count((0x0140, OFF)), 2)
        self.assertIn('警告', said[-1])

    def test_cancel_during_hold_closes_hotspot(self):
        async def scenario(card):
            task = asyncio.create_task(run(card, 60, lambda *_: None))
            await asyncio.sleep(.05)
            task.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await task
        card = FakeCard({ON: ON, OFF: OFF})
        asyncio.run(scenario(card))
        self.assertEqual(card.writes, [(0x0140, ON), (0x0140, OFF)])
        self.assertTrue(card.closed)

    def test_everything_else_rejected_before_write(self):
        card = FakeCard({})
        card.authed = True
        for cmd in range(0x0600):
            for body in (b'', ON, OFF, b'\x02', b'2026.ogg'):
                if (cmd, body) in {(0x0050, b''), (0x0140, ON), (0x0140, OFF)}:
                    continue
                with self.assertRaises(ValidationError):
                    self._send(card, cmd, body)
        self.assertEqual(card.writes, [])

    @staticmethod
    def _send(card, cmd, body):
        # Rejection happens before any await, so one step is enough.
        coroutine = card.send(cmd, body)
        try:
            coroutine.send(None)
        finally:
            coroutine.close()


if __name__ == '__main__':
    unittest.main()
