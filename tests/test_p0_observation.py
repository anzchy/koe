"""Strict date compatibility and read-only observation using synthetic records."""
import asyncio
from contextlib import asynccontextmanager
from copy import deepcopy
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'getseed-cli'))
from validation import normalize_recording_time, parse_list, ValidationError
from p0_readonly import Snapshot, ListingObservation, ProbeStop, RetentionWorkflow, app_main, inspect_live
from test_p0_readonly import Scanner, SyntheticClient, SyntheticReadOnlyCard, ROWS
from getseed import C_STORAGE, C_LIST, C_STATUS, C_DOWNLOAD, build_frame


class DateTests(unittest.TestCase):
    def test_exact_formats_calendar_and_canonical_value(self):
        for value,canonical in [('20240229123456','20240229123456'),
                                ('2024-02-29 12:34:56','20240229123456'),
                                ('0001-01-01 00:00:00','00010101000000'),
                                ('99991231235959','99991231235959')]:
            self.assertEqual(normalize_recording_time(value),canonical)

    def test_all_other_date_formats_and_invalid_calendar_rejected(self):
        for value in ('2025-02-29 00:00:00','20250229000000','2026-04-31 00:00:00',
                      '2026-01-01T00:00:00','2026-01-01 00:00:00Z','2026-01-01 00:00:00+08:00',
                      '2026-1-01 00:00:00','2026/01/01 00:00:00','2026-01-01 24:00:00',
                      '2026-01-01 00:00:60',' 20260101000000','20260101000000 ',
                      '20260101000000\n','2026-01-01 00:00:00.000','00000101000000',
                      '20260101','２０２６０１０１００００００',None):
            with self.subTest(kind=str(type(value))):
                with self.assertRaises(ValidationError):
                    normalize_recording_time(value)

    def test_list_normalizes_both_and_deduplicates_only_equal_metadata(self):
        rows=parse_list('1,synthetic,2024-02-29 12:34:56,73;1,synthetic,20240229123456,73;')
        self.assertEqual(rows,[dict(index='1',name='synthetic',time='20240229123456',size=73)])
        with self.assertRaises(ValidationError):
            parse_list('1,synthetic,2024-02-29 12:34:56,73;1,synthetic,20240229123456,74;')

    def test_snapshot_normalizes_but_keeps_independent_count_gate(self):
        rows=deepcopy(ROWS)
        rows[0]['time']='2026-01-01 00:00:00'
        self.assertEqual(Snapshot('0.2.5',2,tuple(rows)).records[0]['time'],'20260101000000')
        with self.assertRaises(ProbeStop):
            Snapshot('0.2.5',3,tuple(rows))


class ObservationTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        Scanner.devices=('Get-synthetic-only',)
        SyntheticClient.instances=[]
        SyntheticClient.count=2
        SyntheticClient.list_bodies=None
        SyntheticClient.storage_body=struct.pack('<III',2,1000,123)
        SyntheticClient.changed_during_list=False

    async def inspect(self):
        return await inspect_live(scanner=Scanner,client_factory=SyntheticClient,
                                  credential_provider=lambda:'ab'*16,card_factory=SyntheticReadOnlyCard)

    async def test_unknown_tail_is_observed_not_interpreted_as_error_or_idle(self):
        result=await self.inspect()
        public=result.public()
        self.assertTrue(public['observation_only'])
        self.assertEqual(public['storage_trailer'],'unknown')
        self.assertFalse(public['recording_state_verified'])
        self.assertFalse(public['download_authorized'])
        self.assertEqual(public['storage_count'],2)
        self.assertEqual(public['responses']['storage'],dict(count=1,sizes=[12]))
        self.assertEqual(public['responses']['list']['count'],1)
        self.assertEqual(SyntheticClient.instances[-1].commands,[C_STORAGE,C_STATUS,C_LIST])

    async def test_tail_and_free_space_changes_do_not_fake_count_change(self):
        class VaryingTail(SyntheticClient):
            async def write_gatt_char(self,*args,**kwargs):
                await super().write_gatt_char(*args,**kwargs)
                from getseed import CH_NOTIFY, iter_frames
                cmd=iter_frames(bytearray(args[1]))[0][0]
                if cmd==C_STORAGE:
                    self.callbacks[CH_NOTIFY](None,build_frame(C_STORAGE,struct.pack('<III',2,999,456)))
        result=await inspect_live(scanner=Scanner,client_factory=VaryingTail,
                                  credential_provider=lambda:'ab'*16,card_factory=SyntheticReadOnlyCard)
        self.assertEqual(result.storage_count,2)
        self.assertFalse(result.recording_state_verified)

    async def test_partial_and_overreported_counts_are_not_complete(self):
        for count in (1,3):
            SyntheticClient.storage_body=struct.pack('<III',count,1000,123)
            result=await self.inspect()
            public=result.public()
            self.assertEqual(public['coverage']['independent_device_count'],count)
            self.assertEqual(public['coverage']['strictly_parsed_unique'],2)
            self.assertFalse(public['complete_by_storage_count'])
            self.assertFalse(public['download_authorized'])

    async def test_strict_storage_mode_and_download_gate_remain(self):
        card=SyntheticReadOnlyCard()
        await card.connect_device(object(),'ab'*16,client_factory=SyntheticClient)
        try:
            with self.assertRaises(ProbeStop) as caught:
                await card.storage_count(timeout=0.005)
            self.assertEqual(caught.exception.code,'UNVERIFIED_STORAGE_TRAILER_STOP')
            with self.assertRaises(ProbeStop):
                await card.download('synthetic-a')
        finally:
            await card.close()

    async def test_observation_cannot_authorize_retention_download(self):
        result=await self.inspect()
        opened=[]
        @asynccontextmanager
        async def factory():
            opened.append(True)
            yield object()
        workflow=RetentionWorkflow(factory)
        workflow.before=result
        with self.assertRaises(ProbeStop) as caught:
            await workflow.complete('S001',download_authorized=True)
        self.assertEqual(caught.exception.code,'RECORDING_STATE_UNVERIFIED_STOP')
        self.assertEqual(opened,[])

    async def test_formatted_time_in_actual_notification_path(self):
        SyntheticClient.list_bodies=['1,synthetic-a,2026-01-01 00:00:00,'+str(ROWS[0]['size'])+';',
                                     '2,synthetic-b,20260101000001,8192;']
        result=await self.inspect()
        self.assertEqual(result.records[0]['time'],'20260101000000')
        self.assertEqual(result.public()['responses']['list']['count'],2)

    async def test_bad_calendar_and_conflict_are_not_partial_success(self):
        for bodies in (['1,synthetic-a,2025-02-29 00:00:00,73;'],
                       ['1,synthetic-a,20260101000000,73;','1,synthetic-a,20260101000000,74;']):
            SyntheticClient.list_bodies=bodies
            with self.assertRaises(ValidationError):
                await self.inspect()
            self.assertTrue(SyntheticClient.instances[-1].disconnected)
            self.assertNotIn(C_DOWNLOAD,SyntheticClient.instances[-1].commands)


class ObservationResultTests(unittest.TestCase):
    def test_partial_result_is_explicit_and_safe(self):
        async def simulated(**kwargs):
            return ListingObservation('0.2.5',3,tuple(ROWS),storage_response_sizes=(12,),list_response_sizes=(80,))
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'observation.json'
            with patch('p0_readonly.inspect_live',simulated):
                self.assertEqual(app_main(path),0)
            result=json.loads(path.read_text())
            self.assertEqual(result['status'],'LIST_PARTIAL_COUNT_MISMATCH')
            self.assertFalse(result['complete_by_storage_count'])
            self.assertFalse(result['download_authorized'])
            self.assertFalse(result['audio_downloaded'])
            self.assertNotIn('synthetic-a',path.read_text())
