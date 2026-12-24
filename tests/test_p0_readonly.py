"""Synthetic P0-B checks. No discovery backend, auth module, or device is used."""
import asyncio
from contextlib import asynccontextmanager
from copy import deepcopy
import io
import json
from pathlib import Path
from types import SimpleNamespace
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/'getseed-cli'))
from p0_readonly import (ProbeStop, ReadOnlyCard, Snapshot, RetentionWorkflow,
                         owner_credential, discover_unique, inspect_live,
                         assert_comparable, known_firmware, app_main,
                         advertisement_firmware, device_info_firmware, resolve_firmware,
                         firmware_structure)
from getseed import build_frame, iter_frames, C_STORAGE, C_LIST, C_STATUS, C_DOWNLOAD, C_SYNC_TIME
from validation import ValidationError
from test_p0 import FakeCard, V

RAW = bytes.fromhex(V['expected_hex'])
ROWS = [dict(index='1', name='synthetic-a', time='20260101000000', size=len(RAW)),
        dict(index='2', name='synthetic-b', time='20260101000001', size=8192)]


def snapshot(rows=None, *, state=True):
    rows = deepcopy(ROWS if rows is None else rows)
    return Snapshot('0.2.5', len(rows), tuple(rows), state)


class Scanner:
    devices = ()
    @classmethod
    async def discover(cls, **kwargs):
        return {str(i): (SimpleNamespace(name=name), SimpleNamespace(local_name=name))
                for i, name in enumerate(cls.devices)}


class SyntheticClient:
    instances = []
    count = 2
    storage_body = None
    list_bodies = None
    changed_during_list = False
    def __init__(self, device, **kwargs):
        self.device = device
        self.callbacks = {}
        self.commands = []
        self.disconnected = False
        self.services = SimpleNamespace(get_characteristic=lambda _: None)
        type(self).instances.append(self)
    async def connect(self): pass
    async def start_notify(self, channel, callback): self.callbacks[channel] = callback
    async def stop_notify(self, channel): pass
    async def disconnect(self): self.disconnected = True
    async def write_gatt_char(self, channel, wire, **kwargs):
        from getseed import CH_NOTIFY
        cmd, body = iter_frames(bytearray(wire))[0]
        self.commands.append(cmd)
        callback = self.callbacks[CH_NOTIFY]
        if cmd == C_STORAGE:
            storage = self.storage_body if self.storage_body is not None else struct.pack('<III',self.count,1000,0)
            callback(None,build_frame(C_STORAGE,storage))
        if cmd == C_LIST:
            if self.changed_during_list:
                callback(None,build_frame(C_STORAGE,struct.pack('<III',99,1000,0)))
            bodies = self.list_bodies
            if bodies is None:
                bodies = [';'.join(','.join(str(row[key]) for key in ('index','name','time','size')) for row in ROWS)]
            for body in bodies:
                callback(None, build_frame(C_LIST,body.encode()))


class SyntheticReadOnlyCard(ReadOnlyCard):
    async def authenticate(self):
        info = bytearray(16)
        info[0] = 0x81
        info[9:11] = b'\x02\x05'
        self.data_plain = [bytes(info), b'\xc3\x01\x00\x01'+b'\0'*12]
        self.authed = True
        return True
    async def snapshot(self, **kwargs):
        kwargs.setdefault('timeout',0.005)
        kwargs.setdefault('storage_timeout',0.005)
        return await super().snapshot(**kwargs)


class ReadOnlyTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        Scanner.devices = ()
        SyntheticClient.instances = []
        SyntheticClient.count = 2
        SyntheticClient.storage_body = None
        SyntheticClient.list_bodies = None
        SyntheticClient.changed_during_list = False

    async def inspect(self):
        return await inspect_live(scanner=Scanner, client_factory=SyntheticClient,
                                  credential_provider=lambda:'ab'*16,
                                  card_factory=SyntheticReadOnlyCard)

    async def test_zero_or_multiple_never_loads_credential_or_connects(self):
        for devices in ((),('Other',),('Get-fake-a','Get-fake-b')):
            Scanner.devices = devices
            calls=[]
            with self.assertRaises(ProbeStop):
                await inspect_live(scanner=Scanner,client_factory=SyntheticClient,
                                   credential_provider=lambda:calls.append('credential'))
            self.assertEqual(calls,[])
            self.assertEqual(SyntheticClient.instances,[])

    async def test_verified_independent_count_and_no_mutating_commands(self):
        Scanner.devices = ('Get-fake-only',)
        result=await self.inspect()
        self.assertEqual(result.storage_count,2)
        self.assertEqual(result.public()['list_count'],2)
        self.assertEqual([s['sample'] for s in result.public()['samples']],['S001','S002'])
        client=SyntheticClient.instances[0]
        self.assertEqual(client.commands,[C_STORAGE,C_STATUS,C_LIST])
        self.assertTrue(client.disconnected)
        self.assertFalse(result.recording_state_verified)
        self.assertNotIn('synthetic-a',json.dumps(result.public()))
        self.assertNotIn('synthetic-a',repr(result))

    async def test_count_not_taken_from_list(self):
        Scanner.devices = ('Get-fake-only',)
        SyntheticClient.count = 3
        result = await self.inspect()
        self.assertEqual(result.storage_count,3)
        self.assertEqual(len(result.records),2)
        self.assertFalse(result.public()['complete_by_storage_count'])
        self.assertFalse(result.public()['download_authorized'])
        self.assertTrue(SyntheticClient.instances[-1].disconnected)
        self.assertNotIn(C_DOWNLOAD,SyntheticClient.instances[-1].commands)

    async def test_storage_malformed_or_unknown_state_stops_before_list(self):
        Scanner.devices = ('Get-fake-only',)
        for body in (b'', b'\0'*8, struct.pack('<III',100001,1,0)):
            with self.subTest(size=len(body)):
                SyntheticClient.storage_body=body
                with self.assertRaises((ProbeStop,ValidationError)):
                    await self.inspect()
                self.assertNotIn(C_LIST,SyntheticClient.instances[-1].commands)
                self.assertTrue(SyntheticClient.instances[-1].disconnected)

    async def test_storage_change_stops(self):
        Scanner.devices = ('Get-fake-only',)
        SyntheticClient.changed_during_list=True
        with self.assertRaises(ProbeStop):
            await self.inspect()
        self.assertTrue(SyntheticClient.instances[-1].disconnected)

    async def test_multiple_list_responses(self):
        Scanner.devices = ('Get-fake-only',)
        SyntheticClient.list_bodies=['1,synthetic-a,20260101000000,'+str(len(RAW))+';',
                                     '2,synthetic-b,20260101000001,8192;']
        result=await self.inspect()
        self.assertEqual(result.storage_count,2)

    async def test_live_download_and_sync_forbidden(self):
        card=ReadOnlyCard()
        card.authed=True
        for command in (C_DOWNLOAD,C_SYNC_TIME,0x0041,0x0044,0xffff):
            with self.assertRaises(ProbeStop):
                await card.send(command)
        with self.assertRaises(ProbeStop):
            await card.download('synthetic-a')

    async def test_authentication_failure_closes_without_control_requests(self):
        class Rejected(SyntheticReadOnlyCard):
            async def authenticate(self): return False
        card=Rejected()
        with self.assertRaises(ProbeStop):
            await card.connect_device(object(),'ab'*16,client_factory=SyntheticClient)
        client=SyntheticClient.instances[-1]
        self.assertTrue(client.disconnected)
        self.assertEqual(client.commands,[])
        self.assertIsNone(card.auth_key)

    async def test_authentication_confirmation_not_loosened(self):
        class BadConfirmation(SyntheticReadOnlyCard):
            async def authenticate(self):
                await super().authenticate()
                self.data_plain[-1]=b'\xc3\x01\x00\x00'+b'\0'*12
                return True
        with self.assertRaises(ProbeStop):
            await BadConfirmation().connect_device(object(),'ab'*16,client_factory=SyntheticClient)
        self.assertTrue(SyntheticClient.instances[-1].disconnected)

    async def test_scan_initialization_gap_is_reproduced_without_ble(self):
        # Known running-v1 limitation: discover's timeout does not cover scanner
        # initialization. Test watchdog bounds this synthetic wait, not the app.
        class WaitingScanner:
            @classmethod
            async def discover(cls, **kwargs):
                await asyncio.Event().wait()
        with self.assertRaises(asyncio.TimeoutError):
            await asyncio.wait_for(discover_unique(scanner=WaitingScanner,timeout=0.001),0.02)


class RetentionTests(unittest.IsolatedAsyncioTestCase):
    def factory(self, *, after=None, reconnected=None, fail_after=False, firmware='0.2.5'):
        events=[]
        states=[snapshot(), after or snapshot(), reconnected or snapshot()]
        @asynccontextmanager
        async def session():
            number=sum(e.startswith('open:') for e in events)
            label='ABC'[number]
            events.append('open:'+label)
            class Phase:
                async def snapshot(self):
                    events.append('list:'+label)
                    if label=='B' and fail_after:
                        raise ProbeStop('INDEPENDENT_STORAGE_COUNT_UNAVAILABLE')
                    return states[number]
                async def download(self,name,expected_size=None):
                    events.append('download:'+label)
                    self_test=FakeCard(V['downloads'][0]['notifications'])
                    return await self_test.download(name,timeout_s=0.025,expected_size=expected_size)
            phase=Phase()
            phase.firmware=firmware if label=='B' else '0.2.5'
            try: yield phase
            finally: events.append('close:'+label)
        return session,events

    async def test_A_B_C_order_and_local_integrity(self):
        factory,events=self.factory()
        workflow=RetentionWorkflow(factory)
        await workflow.read_before()
        result=await workflow.complete('S001',download_authorized=True)
        self.assertEqual(events,['open:A','list:A','close:A','open:B','download:B','list:B','close:B','open:C','list:C','close:C'])
        self.assertEqual(result['sha256'],V['expected_sha256'])
        self.assertEqual(result['A'],result['B'])
        self.assertEqual(result['A'],result['C'])

    async def test_no_target_authorization_no_B(self):
        factory,events=self.factory()
        workflow=RetentionWorkflow(factory)
        await workflow.read_before()
        with self.assertRaises(ProbeStop):
            await workflow.complete('S001')
        self.assertEqual(events,['open:A','list:A','close:A'])

    async def test_before_state_unknown_no_B(self):
        factory,events=self.factory()
        workflow=RetentionWorkflow(factory)
        await workflow.read_before()
        workflow.before=snapshot(state=False)
        with self.assertRaises(ProbeStop):
            await workflow.complete('S001',download_authorized=True)
        self.assertNotIn('open:B',events)

    async def test_disappearance_or_unknown_list_stops_before_C(self):
        for after,fail in ((snapshot([ROWS[1]]),False),(snapshot(),True)):
            factory,events=self.factory(after=after,fail_after=fail)
            workflow=RetentionWorkflow(factory)
            await workflow.read_before()
            with self.assertRaises(ProbeStop):
                await workflow.complete('S001',download_authorized=True)
            self.assertNotIn('open:C',events)
            self.assertIn('close:B',events)

    async def test_reconnect_changes_not_reported_retained(self):
        factory,events=self.factory(reconnected=snapshot([ROWS[1]]))
        workflow=RetentionWorkflow(factory)
        await workflow.read_before()
        with self.assertRaises(ProbeStop):
            await workflow.complete('S001',download_authorized=True)
        self.assertEqual(events[-1],'close:C')

    async def test_firmware_change_stops_before_download(self):
        factory,events=self.factory(firmware='unsupported')
        workflow=RetentionWorkflow(factory)
        await workflow.read_before()
        with self.assertRaises(ProbeStop):
            await workflow.complete('S001',download_authorized=True)
        self.assertNotIn('download:B',events)
        self.assertNotIn('open:C',events)


class PrivacyTests(unittest.TestCase):
    def test_utf8_source_and_chinese_path_under_ascii_isolated_python(self):
        import subprocess
        with tempfile.TemporaryDirectory() as temp:
            source=Path(temp)/'\u5408\u6210\u6e90\u7801.py'
            source.write_text('# \u4e2d\u6587\u5408\u6210\u5bf9\u7167\nDEFAULT_AUTH_KEY_HEX="'+'ab'*16+'"\n',encoding='utf-8')
            code=(
                'import locale,sys\nfrom pathlib import Path\n'
                'locale.setlocale(locale.LC_CTYPE,"C")\n'
                f'sys.path.insert(0,{json.dumps(str(ROOT/"getseed-cli"))})\n'
                'from p0_readonly import owner_credential\n'
                f'p=Path({json.dumps(str(source))})\n'
                'try: p.read_text()\n'
                'except UnicodeDecodeError: pass\n'
                'else: raise RuntimeError("ASCII negative control did not reject UTF-8")\n'
                'assert len(owner_credential(use_owner_client=True,environ={},owner_path=p))==32\n'
                'print("ASCII_ISOLATED_UTF8_SOURCE_AND_PATH_PASS")\n'
            )
            result=subprocess.run([sys.executable,'-I','-X','utf8=0','-c',code],capture_output=True,text=True,timeout=10)
            self.assertEqual(result.returncode,0,'Isolated UTF-8 synthetic check failed')
            self.assertEqual(result.stdout.strip(),'ASCII_ISOLATED_UTF8_SOURCE_AND_PATH_PASS')

    def test_owner_source_uses_utf8_independent_of_locale(self):
        from unittest.mock import Mock
        source = Mock()
        source.read_text.return_value = '# \u4e2d\u6587\nDEFAULT_AUTH_KEY_HEX="'+'ab'*16+'"\n'
        self.assertEqual(owner_credential(use_owner_client=True, environ={}, owner_path=source), 'ab'*16)
        source.read_text.assert_called_once_with(encoding='utf-8')

    def test_owner_read_errors_are_typed_without_sensitive_payloads(self):
        from unittest.mock import Mock
        cases = [(FileNotFoundError('private-path'), 'OWNER_CONFIG_NOT_FOUND'),
                 (PermissionError('private-path'), 'OWNER_CONFIG_PERMISSION_DENIED'),
                 (IsADirectoryError('private-path'), 'OWNER_CONFIG_IS_DIRECTORY'),
                 (OSError('private-path'), 'OWNER_CONFIG_IO_ERROR'),
                 (UnicodeError('private-source'), 'OWNER_CONFIG_UNICODE_ERROR'),
                 (SyntaxError('private-source'), 'OWNER_CONFIG_SYNTAX_ERROR')]
        for error, expected in cases:
            with self.subTest(expected=expected):
                source = Mock()
                source.read_text.side_effect = error
                with self.assertRaises(ProbeStop) as caught:
                    owner_credential(use_owner_client=True, environ={}, owner_path=source)
                self.assertEqual(caught.exception.code, expected)

    def test_blocked_result_keeps_last_stage_without_exception_payload(self):
        async def simulated(*, progress):
            progress('LOADING_OWNER_CONFIG')
            raise ProbeStop('OWNER_CONFIG_PERMISSION_DENIED')
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'result.json'
            with patch('p0_readonly.inspect_live',simulated):
                self.assertEqual(app_main(path),3)
            self.assertEqual(json.loads(path.read_text())['failed_stage'],'LOADING_OWNER_CONFIG')

    def test_owner_bridge_AST_only_and_no_output(self):
        with tempfile.TemporaryDirectory() as temp:
            source=Path(temp)/'owner.py'
            source.write_text('raise RuntimeError("must not execute")\nDEFAULT_AUTH_KEY_HEX="'+'ab'*16+'"\n')
            output=io.StringIO()
            with patch('sys.stdout',output),patch('sys.stderr',output):
                key=owner_credential(use_owner_client=True,environ={},owner_path=source)
            self.assertEqual(key,'ab'*16)
            self.assertEqual(output.getvalue(),'')
            with self.assertRaises(ProbeStop):
                owner_credential(use_owner_client=False,environ={},owner_path=source)

    def test_missing_or_bad_credentials_no_payload(self):
        for value in ('', 'private-invalid-value'):
            with self.assertRaises(ProbeStop) as caught:
                owner_credential(environ={'GETSEED_AUTH_KEY':value})
            self.assertEqual(caught.exception.code,'EXPLICIT_OWNER_CREDENTIAL_REQUIRED')

    def test_result_contains_no_filename_key_or_identity(self):
        async def simulated(**kwargs): return snapshot(state=False)
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'result.json'
            with patch('p0_readonly.inspect_live',simulated),patch('sys.stdout',new_callable=io.StringIO) as stdout:
                self.assertEqual(app_main(path),0)
            payload=path.read_text()
            self.assertNotIn('synthetic-a',payload)
            self.assertNotIn('synthetic-b',payload)
            self.assertNotIn('auth_key',payload.lower())
            self.assertNotIn('address',payload.lower())
            self.assertNotIn('raw',payload.lower())
            self.assertEqual(stdout.getvalue(),'')
            self.assertFalse(json.loads(payload)['audio_downloaded'])
            self.assertEqual(path.stat().st_mode & 0o777,0o600)

    def test_snapshot_defensively_copies_source(self):
        rows=deepcopy(ROWS)
        result=Snapshot('0.2.5',2,tuple(rows))
        rows[0]['size']=1
        self.assertEqual(result.records[0]['size'],len(RAW))
        with self.assertRaises(TypeError):
            result.records[0]['size']=1

    def test_unknown_firmware_and_invalid_time_are_not_inferred(self):
        self.assertIsNone(known_firmware([b'\x81']))
        invalid=deepcopy(ROWS)
        invalid[0]['time']='not-a-date'
        with self.assertRaises(ProbeStop):
            snapshot(invalid)


if __name__=='__main__':
    unittest.main()


class AdvertisementFirmwareTests(unittest.IsolatedAsyncioTestCase):
    payload = bytes(8) + bytes([2, 5])

    def test_documented_payload_and_public_manufacturer_required(self):
        evidence=advertisement_firmware({0x544A:self.payload})
        self.assertEqual(evidence['version'],'0.2.5')
        self.assertEqual(resolve_firmware([evidence]),'0.2.5')
        for data in ({0x1234:self.payload}, {0x544A:self.payload[:-1]},
                     {0x544A:self.payload+b'\0'}, {0x544A:bytes(6)+b'\x01\0\x02\x05'},
                     {0x544A:'not-bytes'}):
            with self.subTest(kind=type(data[ next(iter(data)) ]).__name__):
                with self.assertRaises(ProbeStop):
                    resolve_firmware([advertisement_firmware(data)])

    def test_unknown_or_unsupported_version_never_assumed(self):
        for payload in (bytes(10),bytes(8)+bytes([1,8]),bytes(8)+bytes([2,7])):
            with self.assertRaises(ProbeStop):
                resolve_firmware([advertisement_firmware({0x544A:payload})])
        with self.assertRaises(ProbeStop):
            resolve_firmware([advertisement_firmware({})])

    def test_sources_must_agree(self):
        packet=bytearray(16)
        packet[0]=0x81
        packet[9:11]=bytes([2,7])
        with self.assertRaises(ProbeStop) as caught:
            resolve_firmware([advertisement_firmware({0x544A:self.payload}),device_info_firmware([bytes(packet)])])
        self.assertEqual(caught.exception.code,'CONFLICTING_FIRMWARE_EVIDENCE')

    def test_invalid_present_optional_response_is_not_ignored(self):
        with self.assertRaises(ProbeStop):
            resolve_firmware([advertisement_firmware({0x544A:self.payload}),device_info_firmware([bytes([0x81])])])

    async def test_unique_candidate_keeps_its_own_advertisement(self):
        selected=SimpleNamespace(name='Get-synthetic-only')
        good=self.payload
        class SelectedScanner:
            @classmethod
            async def discover(cls,**kwargs):
                return {'first':(selected,SimpleNamespace(manufacturer_data={0x544A:good})),
                        'other':(SimpleNamespace(name='Other'),SimpleNamespace(manufacturer_data={0x544A:bytes(8)+bytes([2,7])}))}
        class AdvertisementOnly(SyntheticReadOnlyCard):
            async def authenticate(self):
                await super().authenticate()
                self.data_plain=[p for p in self.data_plain if p[0]!=0x81]
                return True
        SyntheticClient.storage_body=None
        SyntheticClient.list_bodies=None
        SyntheticClient.changed_during_list=False
        SyntheticClient.count=2
        result=await inspect_live(scanner=SelectedScanner,client_factory=SyntheticClient,
                                  credential_provider=lambda:'ab'*16,card_factory=AdvertisementOnly)
        self.assertEqual(result.firmware,'0.2.5')
        self.assertIs(SyntheticClient.instances[-1].device,selected)
        self.assertEqual(SyntheticClient.instances[-1].commands,[C_STORAGE,C_STATUS,C_LIST])

    async def test_gatt_conflict_stops_before_storage(self):
        class ConflictingGatt(SyntheticClient):
            def __init__(self,*args,**kwargs):
                super().__init__(*args,**kwargs)
                self.services=SimpleNamespace(get_characteristic=lambda _:True)
            async def read_gatt_char(self,_): return b'0.2.7'
        card=SyntheticReadOnlyCard()
        with self.assertRaises(ProbeStop) as caught:
            await card.connect_device(object(),'ab'*16,client_factory=ConflictingGatt,
                                      manufacturer_data={0x544A:self.payload})
        self.assertEqual(caught.exception.code,'CONFLICTING_FIRMWARE_EVIDENCE')
        self.assertEqual(ConflictingGatt.instances[-1].commands,[])
        self.assertTrue(ConflictingGatt.instances[-1].disconnected)
        diagnostics=json.dumps(card.public_diagnostics())
        self.assertIn('0.2.7',diagnostics)
        self.assertIn('gatt',diagnostics)
        self.assertNotIn('auth_key',diagnostics)

    def test_public_failure_summary_has_only_version_sizes_counts(self):
        async def simulated(*,progress):
            progress('READING_FIRMWARE')
            error=ProbeStop('UNSUPPORTED_FIRMWARE')
            error.p0_diagnostics=dict(firmware=None,firmware_evidence=[advertisement_firmware({0x544A:bytes(8)+bytes([2,7])})])
            raise error
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'summary.json'
            with patch('p0_readonly.inspect_live',simulated):
                self.assertEqual(app_main(path),3)
            summary=json.loads(path.read_text())
            self.assertEqual(summary['failed_stage'],'READING_FIRMWARE')
            evidence=summary['diagnostics']['firmware_evidence'][0]
            self.assertEqual(evidence['version'],'0.2.7')
            self.assertEqual(evidence['response_count'],1)
            self.assertEqual(evidence['response_sizes'],[10])
            for forbidden in ('address','auth_key','manufacturer_data','payload','data_plain'):
                self.assertNotIn(forbidden,path.read_text())


class ExtendedFirmwareStructureTests(unittest.IsolatedAsyncioTestCase):
    # Fictional identity, used only to compare fields in process memory.
    identity=bytes([0x11,0x22,0x33,0x44,0x55,0x66])

    def pair(self):
        advertisement=self.identity+bytes(3)+bytes([2,5])
        info=bytes([0x81])+advertisement+bytes(4)
        return advertisement,info

    def test_fixed_extended_layout_requires_complete_same_source_comparison(self):
        advertisement,info=self.pair()
        summary=firmware_structure({0x544A:advertisement},[info])
        self.assertTrue(summary['extended_layout_verified'])
        layout=summary['layouts'][0]
        for field in ('identity_fields_match','shared_fields_match','advertisement_reserved_zero',
                      'device_info_reserved_zero','version_fields_match'):
            self.assertTrue(layout[field])
        self.assertEqual(layout['advertisement_reserved_bytes'],3)
        self.assertEqual(layout['advertised_version_candidate'],'0.2.5')
        self.assertEqual(layout['device_info_version_candidates'],['0.2.5'])
        self.assertNotIn(self.identity.hex(),json.dumps(summary))
        self.assertNotIn('0.0.2',layout['device_info_version_candidates'])

    def test_each_mismatched_field_and_incomplete_response_stops_verification(self):
        advertisement,info=self.pair()
        for position in (1,7,10,11):
            altered=bytearray(info)
            altered[position]^=1
            self.assertFalse(firmware_structure({0x544A:advertisement},[bytes(altered)])['extended_layout_verified'])
        for packets in ([],[info[:-1]],[info,info[:-1]],[info,bytes([0x81])+bytes(15)]):
            self.assertFalse(firmware_structure({0x544A:advertisement},packets)['extended_layout_verified'])
        self.assertFalse(firmware_structure({0x1234:advertisement},[info])['extended_layout_verified'])

    def test_version_then_status_hypothesis_never_admitted(self):
        advertisement=self.identity+bytes(2)+bytes([2,5])+bytes([3])
        info=bytes([0x81])+advertisement+bytes(4)
        summary=firmware_structure({0x544A:advertisement},[info])
        self.assertFalse(summary['extended_layout_verified'])
        diagnostic=summary['layouts'][1]
        self.assertEqual(diagnostic['layout'],'version_then_status_diagnostic_only')
        self.assertEqual(diagnostic['advertised_version_candidate'],'0.2.5')
        self.assertTrue(diagnostic['shared_fields_match'])

    def test_arbitrary_offsets_not_searched(self):
        advertisement=self.identity+bytes([2,5,0,0,0])
        info=bytes([0x81])+advertisement+bytes(4)
        self.assertFalse(firmware_structure({0x544A:advertisement},[info])['extended_layout_verified'])

    async def test_verified_extended_pair_can_continue_but_unknown_pair_cannot(self):
        advertisement,info=self.pair()
        class Extended(SyntheticReadOnlyCard):
            packet=info
            async def authenticate(self):
                self.data_plain=[self.packet,b'\xc3\x01\x00\x01'+bytes(12)]
                self.authed=True
                return True
        for packet,accept in ((info,True),(info[:-1],False)):
            Extended.packet=packet
            card=Extended()
            if accept:
                await card.connect_device(object(),'ab'*16,client_factory=SyntheticClient,
                                          manufacturer_data={0x544A:advertisement})
                self.assertEqual(card.firmware,'0.2.5')
                self.assertTrue(card.public_diagnostics()['firmware_structure']['extended_layout_verified'])
                await card.close()
            else:
                with self.assertRaises(ProbeStop) as caught:
                    await card.connect_device(object(),'ab'*16,client_factory=SyntheticClient,
                                              manufacturer_data={0x544A:advertisement})
                self.assertEqual(caught.exception.code,'UNVERIFIED_11_BYTE_ADVERTISEMENT_LAYOUT')
                self.assertIsNone(card.firmware)
                self.assertEqual(card.firmware_evidence[1]['version'],None)
                self.assertEqual(SyntheticClient.instances[-1].commands,[])
                self.assertTrue(SyntheticClient.instances[-1].disconnected)
