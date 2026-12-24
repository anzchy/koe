"""Three-target batch using synthetic frames and fresh same-device list sessions."""
from contextlib import asynccontextmanager
from copy import deepcopy
from datetime import datetime,timezone
import hashlib
import json
import os
from pathlib import Path
from types import SimpleNamespace
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'getseed-cli'))
from p0_batch_download import (BatchGrant,BatchJournal,BatchTargetCard,BatchReadOnlyCard,
    LiveBatchSessions,digest_grant,load_batch_grant,execute_batch,app_main,is_full_eight)
from p0_readonly import ListingObservation,ProbeStop
from validation import ValidationError
from test_p0 import V
from test_p0_single_download import Client

RAW=bytes.fromhex(V['expected_hex'])
ORDER=('S002','S004','S007')
ROWS=[dict(index=str(i),name='batch-synthetic-'+str(i),time=f'202601010000{i:02d}',size=len(RAW)) for i in range(1,9)]
INVENTORY=[dict(sample=f'S{i:03d}',time=r['time'],bytes=r['size']) for i,r in enumerate(ROWS,1)]


def grant():
    return BatchGrant(dict(target_order=list(ORDER),inventory=deepcopy(INVENTORY),human_confirmed_recording_stopped=True))


def page(records,count=8):
    return ListingObservation('0.2.5',count,tuple(deepcopy(records)),storage_response_sizes=(12,),
                              list_response_sizes=(100,),response_index_groups=(tuple(int(r['index']) for r in records),))


class Sessions:
    def __init__(self,root,journal,*,bad_receive=False,bad_B_first=False,changed_C=False):
        self.device=object();self.root=Path(root);self.journal=journal
        self.events=[];self.bindings=None;self.bad_receive=bad_receive;self.bad_B_first=bad_B_first
        self.changed_C=changed_C;self.snapshot_number=0;self.downloads=[]
        (self.root/'claims').mkdir(mode=0o700,exist_ok=True)
    def bind(self,bindings,order):self.bindings=bindings
    def claim_path(self,alias):return self.root/'claims'/(alias+'.claim')
    def snapshot(self,pair):
        self.snapshot_number+=1
        if self.changed_C and self.snapshot_number>=5:raise ProbeStop('BATCH_INDEPENDENT_COUNT_CHANGED_STOP')
        return page(ROWS[pair[0]-1:pair[1]])
    @asynccontextmanager
    async def readonly(self):
        self.events.append('open-read')
        outer=self
        class Card:
            authed=True;firmware='0.2.5';err=None
            device=outer.device
            async def snapshot(self,*,list_request):
                outer.events.append(('read',list_request))
                return outer.snapshot(list_request)
        try:yield Card()
        finally:self.events.append('close-read')
    @asynccontextmanager
    async def download(self,alias,target_journal):
        if alias not in ORDER:raise ProbeStop('UNSELECTED_TARGET_BLOCKED')
        self.events.append(('open-download',alias))
        real=BatchTargetCard(allowed_row=self.bindings[alias],claim_path=self.claim_path(alias),journal=target_journal)
        real.authed=True;real.firmware='0.2.5';real.device=self.device
        vector=next(r for r in V['downloads'] if r['id']=='missing-crc') if self.bad_receive else V['downloads'][0]
        real.client=Client(real,vector['notifications'])
        outer=self
        class Facade:
            @property
            def err(self):return real.err
            @property
            def dl(self):return real.dl
            def arm(self,*args,**kwargs):real.arm(*args,**kwargs)
            async def download(self,name,**kwargs):
                outer.downloads.append(alias)
                return await real.download(name,timeout_s=0.025,**kwargs)
            async def snapshot(self):
                outer.events.append(('same-download-session-first-window',alias))
                if outer.bad_B_first:raise ValidationError('synthetic post-download list failure')
                return outer.snapshot((1,5))
        try:yield Facade()
        finally:self.events.append(('close-download',alias))


class BatchWorkflowTests(unittest.IsolatedAsyncioTestCase):
    async def run_case(self,root,**kwargs):
        journal=BatchJournal(Path(root)/'result.json',ORDER)
        sessions=Sessions(root,journal,**kwargs)
        await execute_batch(grant(),sessions,Path(root),journal)
        return sessions,journal

    async def test_three_in_order_each_once_same_private_directory_and_ABC(self):
        with tempfile.TemporaryDirectory() as temp:
            sessions,journal=await self.run_case(temp)
            self.assertEqual(sessions.downloads,list(ORDER))
            self.assertEqual(journal.data['status'],'SUCCESS_ALL_THREE_RETENTION_MATCH')
            self.assertEqual(journal.data['saved_count'],3)
            copies=[]
            for index,alias in enumerate(ORDER):
                item=journal.data['items'][alias]
                self.assertTrue(item['download_request_sent'])
                self.assertTrue(item['local_copy_saved'])
                self.assertEqual(set(item['retention']),{'A','B','C'})
                self.assertTrue(item['A_reused_previous_C'] if index else not item['A_reused_previous_C'])
                self.assertTrue(all(item['retention'][phase]['baseline_unchanged'] for phase in 'ABC'))
                for phase in 'ABC':
                    self.assertEqual([r['request'] for r in item['retention'][phase]['windows']],[[1,5],[6,8]])
                saved=Path(item['local_copy']['path']);copies.append(saved)
                self.assertEqual(saved.parent,Path(temp))
                self.assertEqual(saved.read_bytes(),RAW)
                self.assertEqual(item['local_copy']['sha256'],V['expected_sha256'])
                self.assertEqual(saved.stat().st_mode & 0o777,0o600)
                self.assertTrue(sessions.claim_path(alias).exists())
            self.assertEqual(len(set(copies)),3)
            self.assertEqual(sum(e=='open-read' for e in sessions.events),11)
            self.assertEqual(len([e for e in sessions.events if isinstance(e,tuple) and e[0]=='same-download-session-first-window']),3)
            payload=json.dumps(journal.data)
            self.assertNotIn('batch-synthetic-',payload)
            self.assertNotIn('20260101',payload)
            self.assertFalse(journal.data['playback_or_decode_checked'])

    async def test_receive_failure_only_first_attempt_and_read_only_C(self):
        with tempfile.TemporaryDirectory() as temp:
            sessions,journal=await self.run_case(temp,bad_receive=True)
            self.assertEqual(sessions.downloads,[ORDER[0]])
            self.assertEqual(journal.data['saved_count'],0)
            self.assertEqual(journal.data['status'],'STOPPED_DOWNLOAD_OR_B_FAILURE_RETENTION_OBSERVED')
            self.assertIn('C',journal.data['items'][ORDER[0]]['retention'])
            self.assertFalse(journal.data['items'][ORDER[1]]['download_request_attempted'])

    async def test_post_save_receive_error_keeps_copy_and_stops_next(self):
        with tempfile.TemporaryDirectory() as temp:
            sessions,journal=await self.run_case(temp,bad_B_first=True)
            self.assertEqual(sessions.downloads,[ORDER[0]])
            self.assertEqual(journal.data['saved_count'],1)
            item=journal.data['items'][ORDER[0]]
            self.assertEqual(Path(item['local_copy']['path']).read_bytes(),RAW)
            self.assertIn('C',item['retention'])
            self.assertFalse(journal.data['items'][ORDER[1]]['download_request_attempted'])

    async def test_reconnect_count_change_stops_with_saved_copy(self):
        with tempfile.TemporaryDirectory() as temp:
            sessions,journal=await self.run_case(temp,changed_C=True)
            self.assertEqual(sessions.downloads,[ORDER[0]])
            self.assertEqual(journal.data['status'],'STOPPED_C_UNCONFIRMED')
            self.assertEqual(journal.data['saved_count'],1)
            self.assertEqual(Path(journal.data['items'][ORDER[0]]['local_copy']['path']).read_bytes(),RAW)

    async def test_human_confirmation_missing_no_session_or_download(self):
        with tempfile.TemporaryDirectory() as temp:
            journal=BatchJournal(Path(temp)/'result',ORDER);sessions=Sessions(temp,journal)
            permission=grant();permission.config['human_confirmed_recording_stopped']=False
            with self.assertRaises(ProbeStop):await execute_batch(permission,sessions,Path(temp),journal)
            self.assertEqual(sessions.events,[])


class BatchCardTests(unittest.IsolatedAsyncioTestCase):
    async def test_independent_persistent_markers_all_existing_vectors(self):
        for vector in V['downloads']:
            with self.subTest(vector=vector['id']),tempfile.TemporaryDirectory() as temp:
                root=Path(temp);(root/'claims').mkdir(mode=0o700)
                journal=BatchJournal(root/'result',ORDER)
                claim=root/'claims'/('selected.claim')
                target=journal.target(ORDER[0],claim)
                row=ROWS[1]
                card=BatchTargetCard(allowed_row=row,claim_path=claim,journal=target)
                card.authed=True;card.firmware='0.2.5';card.client=Client(card,vector['notifications'])
                with self.assertRaises(ProbeStop):card.arm(ROWS[0],human_stop_confirmed=True)
                card.arm(row,human_stop_confirmed=True)
                if vector['accept']:
                    self.assertEqual(await card.download(row['name'],expected_size=len(RAW),timeout_s=0.025),RAW)
                else:
                    with self.assertRaises((ValidationError,TimeoutError,ProbeStop)):
                        await card.download(row['name'],expected_size=len(RAW),timeout_s=0.025)
                with self.assertRaises(ProbeStop):await card.download(row['name'],expected_size=len(RAW),timeout_s=0.025)
                self.assertEqual(len(card.client.writes),1)
                self.assertTrue(claim.exists())

    async def test_other_five_targets_and_destructive_commands_forbidden(self):
        with tempfile.TemporaryDirectory() as temp:
            journal=BatchJournal(Path(temp)/'result',ORDER)
            sessions=LiveBatchSessions(SimpleNamespace(device=object()),temp,journal,ORDER)
            bindings={r['sample']:ROWS[i] for i,r in enumerate(INVENTORY)}
            sessions.bind(bindings,ORDER)
            for alias in {r['sample'] for r in INVENTORY}-set(ORDER):
                with self.assertRaises(ProbeStop):sessions.claim_path(alias)
                with self.assertRaises(ProbeStop):
                    async with sessions.download(alias,None):pass
            card=BatchReadOnlyCard();card.authed=True
            for command in (0x0145,0x0146,0x0041,0x0044):
                with self.assertRaises(ProbeStop):await card.send(command)

    async def test_count_must_be_eight_before_any_list_request(self):
        from p0_readonly import ReadOnlyCard
        card=BatchReadOnlyCard()
        with patch.object(ReadOnlyCard,'storage_count',return_value=7):
            with self.assertRaises(ProbeStop) as caught:await card.storage_count(observation_only=True)
        self.assertEqual(caught.exception.code,'BATCH_INDEPENDENT_COUNT_CHANGED_STOP')


class GrantAndRelaunchTests(unittest.TestCase):
    def write(self,path,value):
        path.write_text(json.dumps(value),encoding='utf-8');os.chmod(path,0o600)
    def config(self,root):
        payload=dict(schema='koe-p0-list-v1',status='LIST_OBSERVED',firmware='0.2.5',audio_downloaded=False,
            download_authorized=False,complete_by_storage_count=True,storage_count=8,list_count=8,
            samples=[dict(sample=r['sample'],recorded_at=f'2026-01-01T00:00:{i:02d}',bytes=r['bytes']) for i,r in enumerate(INVENTORY,1)])
        baseline=root/'baseline.json';self.write(baseline,payload)
        config=dict(schema='koe-p0-batch-grant-v1',grant_id='synthetic-batch',baseline_path=str(baseline),
            baseline_sha256=hashlib.sha256(baseline.read_bytes()).hexdigest(),inventory=deepcopy(INVENTORY),
            target_order=list(ORDER),output_root=str(root/'GetSeed'),download_authorized=True,
            human_confirmed_recording_stopped=True,human_confirmed_at=datetime.now(timezone.utc).isoformat())
        path=root/'config.json';self.write(path,config)
        return config,path

    def test_sealed_specific_baseline_order_and_exact_three(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);cfg,path=self.config(root);digest=digest_grant(cfg)
            self.assertEqual(load_batch_grant(path,digest).order,ORDER)
            cfg['target_order'].reverse();self.write(path,cfg)
            with self.assertRaises(ProbeStop):load_batch_grant(path,digest)
            cfg['target_order']=[ORDER[0]]*3;self.write(path,cfg)
            with self.assertRaises(ProbeStop):load_batch_grant(path,digest_grant(cfg))

    def test_any_claim_or_uncertain_attempt_blocks_batch_relaunch_and_preserves_result(self):
        for claimed,attempted,sent in ((True,False,False),(False,True,True),(False,True,None)):
            with tempfile.TemporaryDirectory() as temp:
                root=Path(temp);(root/'claims').mkdir()
                path=root/'result.json';journal=BatchJournal(path,ORDER)
                journal.data['items'][ORDER[0]].update(download_request_attempted=attempted,download_request_sent=sent)
                journal.update()
                if claimed:(root/'claims'/'one.claim').write_text('consumed')
                previous=path.read_bytes()
                with patch('p0_batch_download.load_batch_grant') as load:
                    self.assertEqual(app_main(root/'config',path,'unused'),3)
                    load.assert_not_called()
                self.assertEqual(path.read_bytes(),previous)

    def test_permission_wait_prewrite_restart_rechecks_and_archives_without_BLE(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);(root/'claims').mkdir();path=root/'result.json'
            BatchJournal(path,ORDER).update()
            with patch('p0_batch_download.load_batch_grant',side_effect=ProbeStop('SYNTHETIC_STOP')) as load:
                self.assertEqual(app_main(root/'config',path,'unused'),3)
                load.assert_called_once()
            self.assertEqual(len(list(root.glob('pre-download-history-*.json'))),1)
            self.assertEqual(list((root/'claims').glob('*.claim')),[])


if __name__=='__main__':unittest.main()
