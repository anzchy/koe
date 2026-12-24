"""Inclusive-range hypothesis, bounded fresh sessions, no hardware or downloads."""
from contextlib import asynccontextmanager
from copy import deepcopy
import json
from pathlib import Path
from types import SimpleNamespace
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'getseed-cli'))
from p0_pages import collect_pages
from p0_readonly import (ListingObservation,ReadOnlyCard,ProbeStop,inspect_live,
                         archive_public_result,write_public_result,app_main)
from getseed import C_LIST,C_STORAGE,C_STATUS,C_DOWNLOAD,C_SYNC_TIME,CH_NOTIFY,build_frame,iter_frames
from validation import ValidationError
from test_p0_readonly import SyntheticReadOnlyCard


def rows(count):
    return [dict(index=str(i),name='range-synthetic-'+str(i),
                 time=f'2026010100{i//60:02d}{i%60:02d}',size=1000+i)
            for i in range(1,count+1)]


def page(records,count=8,groups=None):
    return ListingObservation('0.2.5',count,tuple(deepcopy(records)),
        storage_response_sizes=(12,),list_response_sizes=(100,),
        response_index_groups=groups if groups is not None else (tuple(int(r['index']) for r in records),))


class RangeTests(unittest.IsolatedAsyncioTestCase):
    def factory(self,specs,*,changed_device_at=None):
        marker=object();events=[]
        @asynccontextmanager
        async def session():
            index=sum(e[0]=='open' for e in events)
            events.append(('open',index))
            class Card:
                device=object() if changed_device_at==index else marker
                firmware='0.2.5';authed=True;err=None
                async def snapshot(self,*,list_request):
                    events.append(('request',list_request))
                    current=specs[index]
                    if isinstance(current,Exception):raise current
                    return current
            try:yield Card()
            finally:events.append(('close',index))
        return session,events

    async def test_eight_requests_one_to_five_then_six_to_eight(self):
        data=rows(8)
        factory,events=self.factory([page(data[:5]),page(data[5:])])
        result=await collect_pages(factory)
        self.assertTrue(result.public()['complete_by_storage_count'])
        self.assertEqual([e[1] for e in events if e[0]=='request'],[(1,5),(6,8)])
        self.assertEqual(len(result.records),8)
        self.assertFalse(result.public()['download_authorized'])
        self.assertEqual(result.public()['pagination']['requests'][0]['response_index_groups'],[[1,2,3,4,5]])

    async def test_one_bounded_boundary_comparison_when_second_short(self):
        data=rows(8)
        factory,events=self.factory([page(data[:5]),page(data[5:7]),page(data[4:8])])
        result=await collect_pages(factory)
        self.assertTrue(result.public()['complete_by_storage_count'])
        self.assertEqual([e[1] for e in events if e[0]=='request'],[(1,5),(6,8),(5,8)])
        self.assertEqual(result.public()['pagination']['requests'][-1]['duplicates_with_prior'],3)

    async def test_zero_based_first_indexes_are_recorded_without_invented_identity(self):
        data=rows(8)
        first=deepcopy(data[:5])
        for i,row in enumerate(first):row['index']=str(i)
        factory,events=self.factory([page(first),page(data[5:])])
        result=await collect_pages(factory)
        self.assertTrue(result.public()['complete_by_storage_count'])
        self.assertEqual(result.public()['pagination']['requests'][0]['first_index_pattern'],'zero_based_contiguous')

    async def test_special_or_missing_first_index_pattern_stops_before_second(self):
        data=rows(8)
        for groups in (((10,20,30,40,50),),((5,4,3,2,1),),((1,),(1,),(1,),(1,),(1,)),()):
            factory,events=self.factory([page(data[:5],groups=groups)])
            result=await collect_pages(factory)
            self.assertEqual(result.stop_reason,'FIRST_PAGE_INDEX_PATTERN_REQUIRES_REVIEW')
            self.assertEqual(len([e for e in events if e[0]=='request']),1)
            self.assertEqual(len(result.records),5)
            self.assertFalse(result.public()['complete_by_storage_count'])

    async def test_response_or_page_local_index_reset_not_global_identity(self):
        data=rows(8);second=deepcopy(data[5:])
        for i,row in enumerate(second,1):row['index']=str(i)
        factory,events=self.factory([page(data[:5]),page(second)])
        result=await collect_pages(factory)
        self.assertEqual(len(result.records),8)
        self.assertEqual(len({r['index'] for r in result.records}),8)
        self.assertTrue(result.public()['complete_by_storage_count'])

    async def test_unchanged_duplicates_only_stay_partial_and_bounded(self):
        data=rows(8)
        factory,events=self.factory([page(data[:5]),page(data[5:6]),page(data[4:6])])
        result=await collect_pages(factory)
        self.assertFalse(result.public()['complete_by_storage_count'])
        self.assertEqual(len([e for e in events if e[0]=='request']),3)
        self.assertEqual(result.public()['coverage']['unknown_count'],2)

    async def test_conflict_excludes_uncertain_record_and_keeps_first_batch(self):
        data=rows(8);bad=deepcopy(data[4:6]);bad[0]['size']+=1
        factory,events=self.factory([page(data[:5]),page(bad)])
        result=await collect_pages(factory)
        self.assertEqual(result.stop_reason,'CROSS_PAGE_RECORD_CONFLICT')
        self.assertFalse(result.public()['complete_by_storage_count'])
        self.assertNotIn('range-synthetic-5',[r['name'] for r in result.records])
        self.assertEqual(result.public()['pagination']['first_page']['parsed_unique'],5)
        self.assertEqual(len([e for e in events if e[0]=='request']),2)

    async def test_count_change_or_receive_error_stops_without_boundary(self):
        data=rows(9)
        for second in (page(data[5:8],9),ValidationError('synthetic CRC'),ProbeStop('DEVICE_ERROR_STOP'),TimeoutError()):
            factory,events=self.factory([page(data[:5]),second])
            result=await collect_pages(factory)
            self.assertFalse(result.public()['complete_by_storage_count'])
            self.assertEqual(len(result.records),5)
            self.assertEqual(len([e for e in events if e[0]=='request']),2)

    async def test_same_device_required_for_new_session(self):
        data=rows(8)
        factory,events=self.factory([page(data[:5]),page(data[5:])],changed_device_at=1)
        result=await collect_pages(factory)
        self.assertEqual(result.stop_reason,'PAGE_DEVICE_CHANGED_STOP')
        self.assertFalse(result.public()['complete_by_storage_count'])
        self.assertEqual(len([e for e in events if e[0]=='request']),1)

    async def test_reply_larger_than_inclusive_window_is_contradictory(self):
        data=rows(8)
        factory,events=self.factory([page(data[:5]),page(data[4:8])])
        result=await collect_pages(factory)
        self.assertEqual(result.stop_reason,'PAGE_REPLY_EXCEEDS_REQUESTED_BOUND')
        self.assertFalse(result.public()['complete_by_storage_count'])

    async def test_lower_neighbor_counts_and_four_window_upper_bound(self):
        for count in (0,1,5,6,7,8,9,10,11,20):
            with self.subTest(count=count):
                data=rows(count)
                chunks=[data[i:i+5] for i in range(0,count,5)] or [[]]
                factory,events=self.factory([page(chunk,count) for chunk in chunks])
                result=await collect_pages(factory)
                self.assertTrue(result.public()['complete_by_storage_count'])
                requested=[e[1] for e in events if e[0]=='request']
                expected=[(1,5)]+[(start,min(start+4,count)) for start in range(6,count+1,5)]
                self.assertEqual(requested,expected)
                for start,end in requested[1:]:self.assertTrue(1<=start<=end<=count and end-start+1<=5)
                self.assertLessEqual(len(requested),4)

    async def test_over_count_limit_only_keeps_first(self):
        for count in (21,100000):
            factory,events=self.factory([page(rows(5),count)])
            result=await collect_pages(factory)
            self.assertFalse(result.public()['complete_by_storage_count'])
            self.assertEqual(len([e for e in events if e[0]=='request']),1)

    async def test_first_batch_is_published_before_later_failure(self):
        factory,events=self.factory([page(rows(5)),TimeoutError()])
        saved=[]
        def progress(stage):pass
        progress.observation=saved.append
        result=await collect_pages(factory,progress=progress)
        self.assertEqual(len(saved),1)
        self.assertEqual(saved[0]['list_count'],5)
        self.assertFalse(saved[0]['complete_by_storage_count'])


class IntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_actual_notifications_keep_raw_numeric_indexes_and_same_device(self):
        data=rows(8);device=SimpleNamespace(name='Get-synthetic-only');instances=[]
        class Scanner:
            @classmethod
            async def discover(cls,**kwargs):return {'synthetic':(device,SimpleNamespace(manufacturer_data={}))}
        class Client:
            def __init__(self,selected,**kwargs):
                self.device=selected;self.callbacks={};self.requests=[];self.closed=False
                self.services=SimpleNamespace(get_characteristic=lambda _:None)
                instances.append(self)
            async def connect(self):pass
            async def start_notify(self,channel,callback):self.callbacks[channel]=callback
            async def stop_notify(self,channel):pass
            async def disconnect(self):self.closed=True
            async def write_gatt_char(self,channel,wire,**kwargs):
                cmd,body=iter_frames(bytearray(wire))[0];self.requests.append(cmd)
                if cmd==C_STORAGE:self.callbacks[CH_NOTIFY](None,build_frame(cmd,struct.pack('<III',8,1000,123)))
                if cmd==C_LIST:
                    start,end=struct.unpack('<II',body)
                    for row in data[start-1:end]:
                        text=','.join(str(row[k]) for k in ('index','name','time','size'))+';'
                        self.callbacks[CH_NOTIFY](None,build_frame(cmd,text.encode()))
        result=await inspect_live(scanner=Scanner,client_factory=Client,credential_provider=lambda:'ab'*16,card_factory=SyntheticReadOnlyCard)
        self.assertTrue(result.public()['complete_by_storage_count'])
        self.assertEqual(len(instances),2)
        self.assertTrue(all(c.device is device and c.closed for c in instances))
        self.assertTrue(all(c.requests==[C_STORAGE,C_STATUS,C_LIST] for c in instances))
        self.assertEqual(result.public()['pagination']['requests'][1]['response_index_groups'],[[6],[7],[8]])
        public=json.dumps(result.public())
        self.assertNotIn('range-synthetic-',public)
        self.assertNotIn('Get-synthetic-only',public)
        self.assertNotIn('auth_key',public)

    async def test_bounded_range_parameters_only_and_download_stays_blocked(self):
        card=ReadOnlyCard();card.authed=True
        card._storage=[(20,1000,123)]
        writes=[]
        class Client:
            async def write_gatt_char(self,channel,wire,**kwargs):writes.append(struct.unpack('<II',iter_frames(bytearray(wire))[0][1]))
        card.client=Client()
        for pair in ((1,5),(6,8),(5,8),(6,7),(11,15),(16,20)):
            await card.send(C_LIST,struct.pack('<II',*pair))
        self.assertEqual(writes,[(1,5),(6,8),(5,8),(6,7),(11,15),(16,20)])
        for pair in ((0,5),(6,5),(1,8),(1,20),(20,21),(5,10)):
            with self.assertRaises(ProbeStop):await card.send(C_LIST,struct.pack('<II',*pair))
        for cmd in (C_DOWNLOAD,C_SYNC_TIME,0x0041,0x0044):
            with self.assertRaises(ProbeStop):await card.send(cmd)
        card._storage=[(7,1000,123)]
        with self.assertRaises(ProbeStop) as caught:
            await card.send(C_LIST,struct.pack('<II',6,8))
        self.assertEqual(caught.exception.code,'LIST_WINDOW_EXCEEDS_DEVICE_COUNT')


class HistoryTests(unittest.TestCase):
    def test_previous_result_survives_atomic_replacement(self):
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'result.json'
            write_public_result(path,dict(status='LIST_OBSERVED',storage_count=3,list_count=3))
            old=path.read_bytes();archive_public_result(path)
            write_public_result(path,dict(status='LAUNCHER_STARTED'))
            history=list((path.parent/'history').glob('*.json'))
            self.assertEqual(len(history),1)
            self.assertEqual(history[0].read_bytes(),old)
            self.assertEqual(history[0].stat().st_mode & 0o777,0o600)

    def test_terminal_app_result_is_archived(self):
        async def observed(**kwargs):return page(rows(8))
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'result.json'
            with patch('p0_readonly.inspect_live',observed):self.assertEqual(app_main(path),0)
            saved=list((path.parent/'history').glob('*.json'))
            self.assertEqual(len(saved),1)
            self.assertEqual(saved[0].read_bytes(),path.read_bytes())


if __name__=='__main__':unittest.main()
