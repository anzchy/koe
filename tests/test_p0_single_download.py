"""Single-download gates, strict receiver, retention, and safe restart; no BLE."""
import asyncio
from contextlib import asynccontextmanager
from copy import deepcopy
from datetime import datetime,timezone
import hashlib
import json
import os
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'getseed-cli'))
from p0_single_download import (Grant,Journal,SingleTargetCard,checked_inventory,grant_digest,load_grant,
    bind_live_target,retention_summary,prepare_output,save_validated,execute,app_main,consume_once)
from p0_readonly import ListingObservation,ProbeStop,ReadOnlyCard
from getseed import C_DOWNLOAD,C_SYNC_TIME,C_ERR,build_frame,iter_frames
from validation import ValidationError
from test_p0 import V

RAW=bytes.fromhex(V['expected_hex'])
ROWS=[dict(index='1',name='synthetic-a',time='20260101000000',size=len(RAW)),
      dict(index='2',name='synthetic-b',time='20260101000001',size=8192),
      dict(index='3',name='synthetic-c',time='20260101000002',size=16384)]
INVENTORY=[dict(sample=f'S{i:03d}',time=r['time'],bytes=r['size']) for i,r in enumerate(ROWS,1)]


def grant():
    return Grant(dict(inventory=deepcopy(INVENTORY),target_alias='S001',human_confirmed_recording_stopped=True))


def observation(rows=None,count=None):
    records=deepcopy(ROWS if rows is None else rows)
    return ListingObservation('0.2.5',len(records) if count is None else count,tuple(records))


class Client:
    def __init__(self,card,notifications,*,write_error=False):
        self.card=card;self.notifications=notifications;self.writes=[];self.write_error=write_error
    async def write_gatt_char(self,channel,wire,**kwargs):
        cmd,body=iter_frames(bytearray(wire))[0]
        self.writes.append((cmd,body))
        if self.write_error: raise OSError('synthetic write completion unknown')
        if cmd==C_DOWNLOAD:
            for chunk in self.notifications:self.card._on_notify(None,bytes.fromhex(chunk))


class SingleReceiverTests(unittest.IsolatedAsyncioTestCase):
    async def test_all_existing_independent_download_vectors(self):
        for row in V['downloads']:
            with self.subTest(vector=row['id']),tempfile.TemporaryDirectory() as temp:
                directory=Path(temp)
                journal=Journal(directory/'evidence.json')
                card=SingleTargetCard(claim_path=directory/'download.claim',journal=journal)
                card.authed=True;card.firmware='0.2.5'
                card.client=Client(card,row['notifications'])
                card.arm(ROWS[0],human_stop_confirmed=True)
                if row['accept']:
                    raw=await card.download('synthetic-a',expected_size=len(RAW),timeout_s=0.025)
                    self.assertEqual(raw,RAW)
                else:
                    with self.assertRaises((ValidationError,TimeoutError,ProbeStop)):
                        await card.download('synthetic-a',expected_size=len(RAW),timeout_s=0.025)
                self.assertEqual(len(card.client.writes),1)
                self.assertTrue((directory/'download.claim').exists())
                with self.assertRaises(ProbeStop):
                    await card.download('synthetic-a',expected_size=len(RAW),timeout_s=0.025)
                self.assertEqual(len(card.client.writes),1)

    async def test_other_target_and_destructive_commands_blocked(self):
        with tempfile.TemporaryDirectory() as temp:
            card=SingleTargetCard(claim_path=Path(temp)/'claim',journal=Journal(Path(temp)/'result'))
            card.authed=True;card.firmware='0.2.5';card.client=Client(card,[])
            with self.assertRaises(ProbeStop):card.arm(ROWS[0],human_stop_confirmed=False)
            card.arm(ROWS[0],human_stop_confirmed=True)
            with self.assertRaises(ProbeStop):await card.download('synthetic-b',expected_size=8192)
            for cmd,body in ((C_DOWNLOAD,bytes(4)+b'synthetic-b'),(C_SYNC_TIME,b''),(0x0041,b''),(0x0044,b'')):
                with self.assertRaises(ProbeStop):await card.send(cmd,body)
            self.assertEqual(card.client.writes,[])
            self.assertFalse((Path(temp)/'claim').exists())

    async def test_unknown_write_status_consumes_claim_and_prohibits_retry(self):
        with tempfile.TemporaryDirectory() as temp:
            directory=Path(temp);journal=Journal(directory/'result')
            card=SingleTargetCard(claim_path=directory/'claim',journal=journal)
            card.authed=True;card.firmware='0.2.5';card.client=Client(card,[],write_error=True)
            card.arm(ROWS[0],human_stop_confirmed=True)
            with self.assertRaises(OSError):await card.download('synthetic-a',expected_size=len(RAW))
            self.assertTrue(journal.data['download_request_attempted'])
            self.assertIsNone(journal.data['download_request_sent'])
            with self.assertRaises(ProbeStop):await card.download('synthetic-a',expected_size=len(RAW))
            self.assertEqual(len(card.client.writes),1)

    async def test_device_error_stays_sticky(self):
        with tempfile.TemporaryDirectory() as temp:
            card=SingleTargetCard(claim_path=Path(temp)/'claim',journal=Journal(Path(temp)/'result'))
            card.authed=True;card.firmware='0.2.5';card.client=Client(card,[])
            card._on_notify(None,build_frame(C_ERR,b'\x01'))
            card.err=None
            with self.assertRaises(ProbeStop):card.arm(ROWS[0],human_stop_confirmed=True)
            self.assertEqual(card.client.writes,[])


class WorkflowTests(unittest.IsolatedAsyncioTestCase):
    def factory(self,journal,*,before=None,after=None,reconnected=None,receive_failure=False,B_failure=False):
        states=[before or observation(),after or observation(),reconnected or observation()]
        events=[]
        @asynccontextmanager
        async def session():
            index=sum(e.startswith('open') for e in events);phase='ABC'[index]
            events.append('open'+phase)
            class Phase:
                err=None;unexpected_transfer=False;dl=None
                async def snapshot(self):
                    events.append('list'+phase)
                    if phase=='B' and B_failure:raise ValidationError('synthetic bad list')
                    return states[index]
                def arm(self,row,**kwargs):
                    self.row=row
                    self_test.assertEqual(row['name'],'synthetic-a')
                async def download(self,name,**kwargs):
                    events.append('download'+phase)
                    journal.update(download_request_attempted=True,download_request_sent=True)
                    if receive_failure:raise TimeoutError()
                    return RAW
            self_test=self
            try:yield Phase()
            finally:events.append('close'+phase)
        return session,events

    async def run_case(self,temp,**kwargs):
        directory=Path(temp);journal=Journal(directory/'result.json')
        factory,events=self.factory(journal,**kwargs)
        await execute(grant(),factory,directory,journal)
        return journal,events

    async def test_success_exactly_one_download_and_ABC(self):
        with tempfile.TemporaryDirectory() as temp:
            journal,events=await self.run_case(temp)
            self.assertEqual(events,['openA','listA','closeA','openB','downloadB','listB','closeB','openC','listC','closeC'])
            self.assertEqual(journal.data['status'],'SUCCESS_RETENTION_MATCH')
            self.assertTrue(journal.data['local_copy_saved'])
            saved=Path(journal.data['local_copy']['path'])
            self.assertEqual(saved.read_bytes(),RAW)
            self.assertEqual(journal.data['local_copy']['sha256'],V['expected_sha256'])

    async def test_baseline_mismatch_or_missing_human_stops_before_B(self):
        for stopped,before in ((False,observation()),(True,observation(ROWS[:2]))):
            with tempfile.TemporaryDirectory() as temp:
                journal=Journal(Path(temp)/'result')
                factory,events=self.factory(journal,before=before)
                permission=grant();permission.config['human_confirmed_recording_stopped']=stopped
                with self.assertRaises(ProbeStop):await execute(permission,factory,Path(temp),journal)
                self.assertNotIn('openB',events)
                self.assertFalse(journal.data['download_request_attempted'])

    async def test_disappeared_B_stops_C_but_keeps_local_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            journal,events=await self.run_case(temp,after=observation(ROWS[1:]))
            self.assertEqual(journal.data['status'],'RETENTION_CHANGED_STOP')
            self.assertNotIn('openC',events)
            self.assertEqual(journal.data['retention']['B']['samples']['S001'],'not_listed')
            self.assertEqual(Path(journal.data['local_copy']['path']).read_bytes(),RAW)

    async def test_B_invalid_list_keeps_copy_and_only_C_observes(self):
        with tempfile.TemporaryDirectory() as temp:
            journal,events=await self.run_case(temp,B_failure=True)
            self.assertEqual(events.count('downloadB'),1)
            self.assertNotIn('downloadC',events)
            self.assertTrue(journal.data['local_copy_saved'])
            self.assertEqual(Path(journal.data['local_copy']['path']).read_bytes(),RAW)
            self.assertEqual(journal.data['status'],'DOWNLOAD_OR_B_FAILED_RETENTION_OBSERVED')

    async def test_receive_failure_only_fresh_C_no_repeat(self):
        with tempfile.TemporaryDirectory() as temp:
            journal,events=await self.run_case(temp,receive_failure=True)
            self.assertFalse(journal.data['local_copy_saved'])
            self.assertEqual(events.count('downloadB'),1)
            self.assertNotIn('listB',events)
            self.assertNotIn('downloadC',events)
            self.assertEqual(journal.data['retention']['C']['samples']['S001'],'present')

    async def test_C_change_preserves_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            journal,events=await self.run_case(temp,reconnected=observation(ROWS[1:]))
            self.assertEqual(journal.data['status'],'RETENTION_CHANGED_STOP')
            self.assertEqual(Path(journal.data['local_copy']['path']).read_bytes(),RAW)


class FilesAndGrantTests(unittest.TestCase):
    def write(self,path,payload):
        path.write_text(json.dumps(payload),encoding='utf-8');os.chmod(path,0o600)

    def config(self,directory):
        base=dict(schema='koe-p0-list-v1',status='LIST_OBSERVED',firmware='0.2.5',audio_downloaded=False,
                  download_authorized=False,complete_by_storage_count=True,storage_count=3,list_count=3,
                  samples=[dict(sample=r['sample'],recorded_at='2026-01-01T00:00:0'+str(i),bytes=r['bytes']) for i,r in enumerate(INVENTORY)])
        baseline=directory/'baseline.json';self.write(baseline,base)
        cfg=dict(schema='koe-p0-single-grant-v1',grant_id='synthetic-grant',baseline_path=str(baseline),
                 baseline_sha256=hashlib.sha256(baseline.read_bytes()).hexdigest(),inventory=deepcopy(INVENTORY),
                 target_alias='S001',output_root=str(directory/'GetSeed'),download_authorized=True,
                 human_confirmed_recording_stopped=True,human_confirmed_at=datetime.now(timezone.utc).isoformat())
        config=directory/'target.json';self.write(config,cfg)
        return cfg,config

    def test_grant_is_private_baseline_bound_and_stop_confirmed(self):
        with tempfile.TemporaryDirectory() as temp:
            cfg,path=self.config(Path(temp));digest=grant_digest(cfg)
            self.assertEqual(load_grant(path,digest).target['sample'],'S001')
            cfg['human_confirmed_recording_stopped']=False;self.write(path,cfg)
            with self.assertRaises(ProbeStop):load_grant(path,digest)
            cfg['human_confirmed_recording_stopped']=True;cfg['target_alias']='S002';self.write(path,cfg)
            with self.assertRaises(ProbeStop):load_grant(path,digest)

    def test_pre_download_restart_uses_fresh_private_output_directory(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)/'GetSeed'
            first=prepare_output(root,len(RAW),'synthetic',expected_root=root)
            second=prepare_output(root,len(RAW),'synthetic',expected_root=root)
            self.assertNotEqual(first,second)
            self.assertEqual(first.stat().st_mode & 0o777,0o700)
            self.assertEqual(second.stat().st_mode & 0o777,0o700)

    def test_saved_copy_uuid_private_and_no_overwrite(self):
        with tempfile.TemporaryDirectory() as temp:
            first=save_validated(RAW,Path(temp));second=save_validated(RAW,Path(temp))
            self.assertNotEqual(first['path'],second['path'])
            self.assertEqual(Path(first['path']).stat().st_mode & 0o777,0o600)
            self.assertEqual(Path(first['path']).read_bytes(),RAW)
            with self.assertRaises(ValidationError):save_validated(RAW[:-1],Path(temp))
            self.assertEqual(len(list(Path(temp).glob('*.ogg'))),2)

    def test_claim_or_ambiguous_status_blocks_relaunch_without_touching_result(self):
        for claimed,attempted,sent in ((True,False,False),(False,True,True),(False,True,None),(False,False,None)):
            with tempfile.TemporaryDirectory() as temp:
                directory=Path(temp);result=directory/'result.json'
                self.write(result,dict(download_request_attempted=attempted,download_request_sent=sent))
                if claimed:consume_once(directory/'download.claim')
                before=result.read_bytes()
                with patch('p0_single_download.load_grant') as load:
                    self.assertEqual(app_main(directory/'config.json',result,'unused'),3)
                    load.assert_not_called()
                self.assertEqual(result.read_bytes(),before)

    def test_safe_no_attempt_restart_archives_evidence_and_rechecks_config(self):
        with tempfile.TemporaryDirectory() as temp:
            directory=Path(temp);result=directory/'result.json'
            self.write(result,dict(download_request_attempted=False,download_request_sent=False))
            with patch('p0_single_download.load_grant',side_effect=ProbeStop('CONFIG_RECHECKED')) as load:
                self.assertEqual(app_main(directory/'config.json',result,'unused'),3)
                load.assert_called_once()
            self.assertEqual(len(list(directory.glob('pre-download-history-*.json'))),1)
            self.assertFalse((directory/'download.claim').exists())

    def test_partial_absence_is_not_a_claim_of_deletion(self):
        bindings=bind_live_target(grant(),observation())
        result=retention_summary(observation(ROWS[1:],count=3),bindings,3)
        self.assertEqual(result['samples']['S001'],'unconfirmed')
        self.assertFalse(result['baseline_unchanged'])


if __name__=='__main__':unittest.main()
