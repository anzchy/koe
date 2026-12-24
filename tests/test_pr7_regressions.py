"""PR7 failure controls: synthetic frames/auth results, no real BLE or secrets."""
import asyncio
from contextlib import asynccontextmanager
from pathlib import Path
from types import SimpleNamespace
import struct
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock,Mock,patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'getseed-cli'))
import getseed
import p0_readonly
from p0_readonly import ProbeStop,ListingObservation
from p0_single_download import SingleTargetCard,Journal,execute,Grant
from validation import Download,ValidationError
from test_p0 import V
from test_p0_single_download import RAW,ROWS,grant,observation
from test_p0_batch_download import Sessions,grant as batch_grant,ORDER
from p0_batch_download import BatchTargetCard
from p0_batch_download import BatchJournal,execute_batch


class LateFrameTests(unittest.IsolatedAsyncioTestCase):
    def card(self,root,kind=SingleTargetCard):
        kwargs=dict(allowed_row=ROWS[0]) if kind is BatchTargetCard else {}
        c=kind(claim_path=root/'claim',journal=Journal(root/'result'),**kwargs)
        c.authed=True;c.firmware='0.2.5';c.dl=Download(expected_size=len(RAW))
        c.dl.feed(getseed.C_FILE_SIZE,struct.pack('<I',len(RAW)))
        c.dl.feed(getseed.C_DATA,struct.pack('<I',len(RAW))+RAW)
        c.dl.feed(getseed.C_DONE,struct.pack('<I',len(RAW)))
        return c

    async def test_clean_completed_transfer_accepts_list_and_disconnect(self):
        for kind in (SingleTargetCard,BatchTargetCard):
            with tempfile.TemporaryDirectory() as temp:
                card=self.card(Path(temp),kind)
                card.client=SimpleNamespace(stop_notify=AsyncMock(),disconnect=AsyncMock())
                with patch.object(p0_readonly.ReadOnlyCard,'snapshot',return_value=observation()):
                    result=await card.snapshot()
                self.assertEqual(result.storage_count,3)
                await card.close()
                card.client.disconnect.assert_awaited_once()
                self.assertIsNone(card.dl.error)

    async def test_late_size_data_done_and_error_before_or_during_list(self):
        variants=[(getseed.C_FILE_SIZE,struct.pack('<I',len(RAW))),
                  (getseed.C_DATA,struct.pack('<I',len(RAW))+RAW),
                  (getseed.C_DONE,struct.pack('<I',len(RAW)))]
        for kind,timing in ((k,t) for k in (SingleTargetCard,BatchTargetCard) for t in ('before','during')):
            for cmd,body in variants:
                with self.subTest(timing=timing,cmd=cmd),tempfile.TemporaryDirectory() as temp:
                    card=self.card(Path(temp),kind)
                    if timing=='before':card._on_notify(None,getseed.build_frame(cmd,body))
                    async def listed(instance,**kwargs):
                        if timing=='during':instance._on_notify(None,getseed.build_frame(cmd,body))
                        return observation()
                    with patch.object(p0_readonly.ReadOnlyCard,'snapshot',listed):
                        with self.assertRaises((ProbeStop,ValidationError)):await card.snapshot()

    async def test_existing_download_error_never_passes_snapshot(self):
        with tempfile.TemporaryDirectory() as temp:
            card=self.card(Path(temp));card.dl.error='synthetic prior transfer error'
            with patch.object(p0_readonly.ReadOnlyCard,'snapshot',return_value=observation()):
                with self.assertRaises((ProbeStop,ValidationError)):await card.snapshot()

    async def test_late_frame_during_disconnect_is_detected_and_disconnect_finishes(self):
        with tempfile.TemporaryDirectory() as temp:
            card=self.card(Path(temp));closed=[]
            async def disconnect():
                card._on_notify(None,getseed.build_frame(getseed.C_DONE,struct.pack('<I',len(RAW))))
                closed.append(True)
            card.client=SimpleNamespace(stop_notify=AsyncMock(),disconnect=disconnect)
            with self.assertRaises((ProbeStop,ValidationError)):await card.close()
            self.assertEqual(closed,[True])

    async def test_single_saved_copy_survives_late_error_before_context_exit(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);journal=Journal(root/'result');events=[]
            @asynccontextmanager
            async def factory():
                index=len([x for x in events if x=='open']);events.append('open')
                class Phase:
                    firmware='0.2.5';err=None;dl=None
                    async def snapshot(self):return observation()
                    def arm(self,*args,**kwargs):pass
                    async def download(self,*args,**kwargs):
                        journal.update(download_request_attempted=True,download_request_sent=True)
                        return RAW
                phase=Phase()
                yield phase
                if index==1:
                    actual=self.card(root)
                    actual.dl.error='synthetic late transfer error before close'
                    await actual.close()
            await execute(grant(),factory,root,journal)
            self.assertNotEqual(journal.data['status'],'SUCCESS_RETENTION_MATCH')
            self.assertTrue(journal.data['local_copy_saved'])
            self.assertEqual(Path(journal.data['local_copy']['path']).read_bytes(),RAW)

    async def test_batch_late_list_error_stops_next_and_preserves_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);journal=BatchJournal(root/'result',ORDER)
            sessions=Sessions(root,journal)
            original=sessions.download
            @asynccontextmanager
            async def late_download(alias,target_journal):
                async with original(alias,target_journal) as card:
                    snapshot=card.snapshot
                    async def listed():
                        result=await snapshot()
                        card.dl.error='synthetic late completion during B list'
                        return result
                    card.snapshot=listed
                    yield card
            sessions.download=late_download
            await execute_batch(batch_grant(),sessions,root,journal)
            self.assertEqual(sessions.downloads,[ORDER[0]])
            self.assertNotEqual(journal.data['status'],'SUCCESS_ALL_THREE_RETENTION_MATCH')
            saved=journal.data['items'][ORDER[0]]['local_copy']['path']
            self.assertEqual(Path(saved).read_bytes(),RAW)


class CredentialAndAuthTests(unittest.IsolatedAsyncioTestCase):
    async def test_scan_command_needs_no_credential_and_uses_only_stub_backend(self):
        import io
        scanner=SimpleNamespace(discover=AsyncMock(return_value={}))
        with patch.dict(sys.modules,{'bleak':SimpleNamespace(BleakScanner=scanner)}),patch.dict(getseed.os.environ,{},clear=True),patch('sys.stdout',new_callable=io.StringIO),patch('sys.stderr',new_callable=io.StringIO):
            self.assertEqual(await getseed.cmd_scan(SimpleNamespace(timeout=0.01,json=True)),0)
        scanner.discover.assert_awaited_once()

    async def test_download_apps_require_configuration_before_discovery_or_output(self):
        import p0_single_download as single
        import p0_batch_download as batch
        for module in (single,batch):
            with patch.object(module,'owner_credential',side_effect=ProbeStop('EXPLICIT_OWNER_CREDENTIAL_REQUIRED')),patch.object(module,'discover_unique',new_callable=AsyncMock) as scan,patch.object(module,'prepare_output') as output:
                with self.assertRaises(ProbeStop):await module.live_run(None,None,None)
                scan.assert_not_called();output.assert_not_called()

    async def test_missing_credential_fails_before_discovery(self):
        scanner=SimpleNamespace(discover=AsyncMock(side_effect=AssertionError('discovery must not run')))
        with patch.dict(p0_readonly.os.environ,{},clear=True):
            with self.assertRaises(ProbeStop):await p0_readonly.inspect_live(scanner=scanner)
        scanner.discover.assert_not_called()

    async def auth_case(self,challenge,success):
        card=getseed.Card(verbose=False,auth_key='ab'*16)
        card.auth_key=bytes(16)
        card.client=SimpleNamespace(stop_notify=AsyncMock(),disconnect=AsyncMock())
        card._send_logical=AsyncMock()
        card._await_plain=AsyncMock(side_effect=[challenge,success])
        proof=Mock(return_value=b'\x33'*12)
        with patch.dict(sys.modules,{'getseed_auth':SimpleNamespace(respond=proof)}),patch.object(getseed.asyncio,'sleep',new=AsyncMock()):
            try:result=await card.authenticate()
            except ValidationError:result=False
        return card,result,proof

    async def test_valid_synthetic_auth_control(self):
        card,result,proof=await self.auth_case(b'\xc2\x01\x00'+bytes(12)+b'\0',b'\xc3\x01\x00\x01'+bytes(12))
        self.assertTrue(result);self.assertTrue(card.authed);proof.assert_called_once()

    async def test_invalid_challenge_never_computes_proof_and_disconnects(self):
        for challenge in (None,b'\xc2\x01\0',b'\xc2\x02\0'+bytes(13),b'\xc2\x01\x07'+bytes(13),b'\xc2\x01\0'+bytes(12)+b'\x01'):
            card,result,proof=await self.auth_case(challenge,b'\xc3\x01\0\x01'+bytes(12))
            self.assertFalse(result);self.assertFalse(card.authed)
            proof.assert_not_called();card.client.disconnect.assert_awaited()

    async def test_invalid_completion_disconnects(self):
        for success in (None,b'\xc3\x01\0\x01',b'\xc3\x02\0\x01'+bytes(12),
                        b'\xc3\x01\0\0'+bytes(12),b'\xc3\x01\x07\x01'+bytes(12),
                        b'\xc3\x01\0\x01'+bytes(11)+b'\x01'):
            card,result,proof=await self.auth_case(b'\xc2\x01\0'+bytes(13),success)
            self.assertFalse(result);self.assertFalse(card.authed);card.client.disconnect.assert_awaited()

    async def test_ordinary_connect_false_auth_cannot_issue_control_commands(self):
        client=SimpleNamespace(connect=AsyncMock(),disconnect=AsyncMock(),start_notify=AsyncMock(),stop_notify=AsyncMock(),
            mtu_size=128,services=SimpleNamespace(get_characteristic=lambda _:True),write_gatt_char=AsyncMock())
        scanner=SimpleNamespace(find_device_by_filter=AsyncMock(return_value=SimpleNamespace(name='Get-synthetic',address='synthetic-only')))
        card=getseed.Card(verbose=False,auth_key='ab'*16)
        card.authenticate=AsyncMock(return_value=False)
        with patch.dict(sys.modules,{'bleak':SimpleNamespace(BleakClient=lambda *a,**k:client,BleakScanner=scanner)}),patch.object(getseed.asyncio,'sleep',new=AsyncMock()):
            with self.assertRaises(ValidationError):await card.connect()
        client.disconnect.assert_awaited()
        for command in (getseed.C_SYNC_TIME,getseed.C_STATUS,getseed.C_LIST,getseed.C_DOWNLOAD):
            with self.assertRaises(ValidationError):await card.send(command)
        client.write_gatt_char.assert_not_called()


if __name__=='__main__':unittest.main()


class HistoryCopyTests(unittest.TestCase):
    def test_python_archive_is_independent_of_in_place_result_write(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);result=root/'result.json'
            before=b'{"status":"OPAQUE_SYNTHETIC_OLD_RESULT"}'
            result.write_bytes(before);result.chmod(0o600)
            p0_readonly.archive_public_result(result)
            result.write_bytes(b'{"status":"NEW_SYNTHETIC_RESULT"}')
            archived=list((root/'history').glob('*.json'))
            self.assertEqual(len(archived),1)
            self.assertEqual(archived[0].read_bytes(),before)
            self.assertNotEqual(result.stat().st_ino,archived[0].stat().st_ino)

    def test_python_archive_failure_does_not_write_over_previous_result(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);result=root/'result.json'
            before=b'opaque non-JSON synthetic old evidence'
            result.write_bytes(before);result.chmod(0o600)
            (root/'history').write_text('not a directory')
            with patch.object(p0_readonly,'inspect_live') as inspect:
                self.assertEqual(p0_readonly.app_main(result),3)
                inspect.assert_not_called()
            self.assertEqual(result.read_bytes(),before)
