import asyncio
import hashlib
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'getseed-cli'))
import getseed as receiver
from validation import Download, ValidationError, validate_ogg

V = json.loads((ROOT/'contracts/p0/v1/receive.json').read_text())


class FakeCard(receiver.Card):
    def __init__(self, notifications):
        super().__init__(verbose=False, do_auth=False)
        self.notifications = notifications

    async def send(self, cmd, body=b''):
        # Exercise production callback and async wait, without BLE/auth imports.
        if cmd in (receiver.C_DOWNLOAD, receiver.C_LIST):
            for part in self.notifications:
                self._on_notify(None, bytes.fromhex(part))


class ReceiveTests(unittest.IsolatedAsyncioTestCase):
    async def test_download_vectors(self):
        for row in V['downloads']:
            with self.subTest(row=row['id']):
                card = FakeCard(row['notifications'])
                if row['accept']:
                    raw = await card.download('synthetic.ogg', timeout_s=0.025)
                    self.assertEqual(raw.hex(), V['expected_hex'])
                    self.assertEqual(hashlib.sha256(raw).hexdigest(), V['expected_sha256'])
                else:
                    with self.assertRaises((ValidationError, TimeoutError)):
                        await card.download('synthetic.ogg', timeout_s=0.025)

    async def test_lists(self):
        for row in V['lists']:
            with self.subTest(row=row['id']):
                card = FakeCard(row['notifications'])
                if row['accept']:
                    result = await card.get_list(timeout=0.025, expected_count=row['count'])
                    self.assertEqual(len(result), row['count'])
                    if row['id'] == 'multiple-responses':
                        self.assertEqual([r['name'] for r in result], ['test-a','test-b'])
                else:
                    with self.assertRaises((ValidationError, TimeoutError)):
                        await card.get_list(timeout=0.025, expected_count=row['count'])

    async def test_delayed_list_responses(self):
        class Delayed(FakeCard):
            async def send(self, cmd, body=b''):
                if cmd == receiver.C_LIST:
                    loop = asyncio.get_running_loop()
                    for delay, part in zip((0.001, 0.015), self.notifications):
                        loop.call_later(delay, self._on_notify, None, bytes.fromhex(part))
        result = await Delayed(V['lists'][0]['notifications']).get_list(timeout=0.03,expected_count=2)
        self.assertEqual([r['name'] for r in result], ['test-a','test-b'])

    async def test_duplicate_data_does_not_extend_stall_timeout(self):
        normal = bytes.fromhex(V['downloads'][0]['notifications'][0])
        frames = receiver.iter_frames(bytearray(normal))
        first = receiver.build_frame(*frames[0])
        chunk = receiver.build_frame(*frames[1])
        class Repeater(FakeCard):
            async def send(self, cmd, body=b''):
                self._on_notify(None,first+chunk)
                loop = asyncio.get_running_loop()
                for delay in (0.01,0.02,0.03):
                    loop.call_later(delay,self._on_notify,None,chunk)
        c = Repeater([])
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(c.download('synthetic',timeout_s=0.025),0.1)
        self.assertIsNotNone(c.protocol_error)
        with self.assertRaises(ValidationError):
            await c.download('synthetic',timeout_s=0.025)
        await asyncio.sleep(0.04)

    async def test_progress_extends_inactivity_deadline(self):
        wire = bytes.fromhex(V['downloads'][0]['notifications'][0])
        frames = receiver.iter_frames(bytearray(wire))
        raw = bytes.fromhex(V['expected_hex'])
        import struct
        class Slow(FakeCard):
            async def send(self,cmd,body=b''):
                loop=asyncio.get_running_loop()
                self._on_notify(None,receiver.build_frame(*frames[0]))
                for number in range(4):
                    chunk=raw[number*len(raw)//4:(number+1)*len(raw)//4]
                    end=(number+1)*len(raw)//4
                    part=receiver.build_frame(receiver.C_DATA,struct.pack('<I',end)+chunk)
                    loop.call_later(0.04*(number+1),self._on_notify,None,part)
                loop.call_later(0.17,self._on_notify,None,receiver.build_frame(*frames[2]))
        result=await Slow([]).download('synthetic',timeout_s=0.07)
        self.assertEqual(result,raw)

    async def test_missing_and_invalid_explicit_credentials(self):
        from unittest.mock import patch
        for key in (None,'invalid','z'*32,' '*32):
            # Supply a fake environment; never inspect actual local credentials.
            with patch.dict(receiver.os.environ,{},clear=True):
                card=receiver.Card(auth_key=key,verbose=False)
                with self.assertRaises(ValidationError):
                    await card.connect()

    async def test_list_size_mismatch(self):
        card=FakeCard(V['downloads'][0]['notifications'])
        with self.assertRaises(ValidationError):
            await card.download('synthetic', expected_size=999, timeout_s=0.025)

    async def test_cancel_poison_session(self):
        card=FakeCard([])
        task=asyncio.create_task(card.download('synthetic',timeout_s=1))
        await asyncio.sleep(0.001)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        with self.assertRaises(ValidationError):
            await card.download('synthetic',timeout_s=0.025)

    async def test_stale_error_does_not_reset(self):
        card=FakeCard(['62616421'])
        card._on_notify(None,b'bad!')
        with self.assertRaises(ValidationError):
            await card.get_list(timeout=0.025,expected_count=0)

    async def test_cli_failure_creates_no_audio(self):
        import tempfile
        from unittest.mock import patch
        from types import SimpleNamespace
        for row in V['downloads']:
            if row['accept']:
                continue
            with self.subTest(row=row['id']):
                class CliCard(FakeCard):
                    def __init__(self,*args,**kw):
                        super().__init__(row['notifications'])
                    async def connect(self,**kw): return self
                    async def sync_time(self): pass
                    async def get_list(self,**kw): return [dict(name='test',size=0)]
                    async def download(self,name,**kw):
                        return await super().download(name,timeout_s=0.025,**kw)
                with tempfile.TemporaryDirectory() as temp:
                    args=SimpleNamespace(out=temp,addr=None,timeout=1,expected_count=1,all=True,name=None,json=False)
                    with patch.object(receiver,'Card',CliCard), patch('sys.stderr'):
                        with self.assertRaises((ValidationError,TimeoutError)):
                            await receiver.cmd_pull(args)
                    self.assertEqual(list(Path(temp).iterdir()),[])

    async def test_cli_success_and_disk_failure(self):
        import tempfile
        from unittest.mock import patch
        from types import SimpleNamespace
        class CliCard(FakeCard):
            def __init__(self,*args,**kw):
                super().__init__(V['downloads'][0]['notifications'])
            async def connect(self,**kw): return self
            async def sync_time(self): pass
            async def get_list(self,**kw): return [dict(name='test',size=0)]
        for disk_failure in (False,True):
            with tempfile.TemporaryDirectory() as temp:
                args=SimpleNamespace(out=temp,addr=None,timeout=1,expected_count=1,all=True,name=None,json=False)
                with patch.object(receiver,'Card',CliCard), patch('sys.stderr'):
                    if disk_failure:
                        with patch.object(receiver.os,'fsync',side_effect=OSError('synthetic disk failure')):
                            with self.assertRaises(OSError):
                                await receiver.cmd_pull(args)
                        self.assertEqual(list(Path(temp).iterdir()),[])
                    else:
                        self.assertEqual(await receiver.cmd_pull(args),0)
                        files=list(Path(temp).glob('*.ogg'))
                        self.assertEqual(len(files),1)
                        self.assertEqual(files[0].read_bytes().hex(),V['expected_hex'])
                        self.assertEqual(list(Path(temp).glob('*.part')),[])

    async def test_destructive_send_blocked(self):
        card=receiver.Card(verbose=False,do_auth=False)
        for cmd in (receiver.C_DELETE,receiver.C_PURGE):
            with self.assertRaises(ValidationError):
                await card.send(cmd)

    async def test_list_requires_fresh_session(self):
        card=FakeCard(V['lists'][0]['notifications'])
        await card.get_list(timeout=0.025,expected_count=2)
        with self.assertRaises(ValidationError):
            await card.get_list(timeout=0.025,expected_count=2)


class ContainerTests(unittest.TestCase):
    def test_vector_regeneration(self):
        import subprocess
        result=subprocess.run([sys.executable,str(ROOT/'tools/p0/build_vectors.py'),'--check'],capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stdout)

    def test_ogg_vectors(self):
        for row in V['ogg']:
            with self.subTest(row=row['id']):
                if row['accept']:
                    validate_ogg(bytes.fromhex(row['hex']))
                else:
                    with self.assertRaises(ValidationError):
                        validate_ogg(bytes.fromhex(row['hex']))

    def test_frame_vector_splits(self):
        wire = bytes.fromhex(V['downloads'][0]['notifications'][0])
        for split in range(len(wire)+1):
            buf=bytearray(wire[:split])
            frames=receiver.iter_frames(buf)
            buf.extend(wire[split:])
            frames+=receiver.iter_frames(buf)
            self.assertEqual([x[0] for x in frames],[0x0245,0x0345,0x0445])
            self.assertEqual(buf,bytearray())

    def test_no_hardware_dependency_loaded(self):
        self.assertNotIn('bleak',sys.modules)
        self.assertNotIn('getseed_auth',sys.modules)
        self.assertNotIn('Crypto.Cipher',sys.modules)


if __name__ == '__main__':
    unittest.main()
