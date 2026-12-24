"""Exactly three local grants, sequential once-only downloads, verified 8-row lists.

No target metadata, credentials or device identity is embedded in this source.
Read-only and previous single-download applications are unchanged.
"""
import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass,field
from datetime import datetime,timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import uuid
from result_history import archive_copy

from p0_readonly import ReadOnlyCard,ProbeStop,discover_unique,owner_credential
from p0_pages import collect_pages
from p0_single_download import (SingleTargetCard,checked_inventory,read_private_json,bind_live_target,
                                retention_summary,prepare_output,save_validated,safe_reason,assert_transfer_clean)


def digest_grant(config):
    fields=('schema','grant_id','baseline_path','baseline_sha256','inventory','target_order',
            'output_root','download_authorized')
    return hashlib.sha256(json.dumps({key:config[key] for key in fields},sort_keys=True,separators=(',',':')).encode()).hexdigest()


@dataclass(frozen=True)
class BatchGrant:
    config:dict=field(repr=False)
    @property
    def inventory(self):return self.config['inventory']
    @property
    def order(self):return tuple(self.config['target_order'])
    @property
    def grant_id(self):return self.config['grant_id']


def load_batch_grant(path,expected_digest,*,now=None):
    config,_=read_private_json(path)
    if config.get('schema')!='koe-p0-batch-grant-v1' or digest_grant(config)!=expected_digest:
        raise ProbeStop('BATCH_GRANT_CHANGED')
    if config.get('download_authorized') is not True or config.get('human_confirmed_recording_stopped') is not True:
        raise ProbeStop('EXPLICIT_BATCH_AUTH_AND_HUMAN_STOP_REQUIRED')
    try:
        confirmed=datetime.fromisoformat(config['human_confirmed_at'])
        if confirmed.tzinfo is None:raise ValueError()
        age=((now or datetime.now(timezone.utc))-confirmed).total_seconds()
        if not 0<=age<=1800:raise ValueError()
    except (ValueError,TypeError,KeyError):
        raise ProbeStop('RECENT_BATCH_HUMAN_STOP_CONFIRMATION_REQUIRED') from None
    baseline,digest=read_private_json(config['baseline_path'])
    inventory=checked_inventory(baseline)
    order=config.get('target_order')
    if digest!=config['baseline_sha256'] or inventory!=config['inventory'] or len(inventory)!=8:
        raise ProbeStop('EXACT_VERIFIED_EIGHT_RECORD_BASELINE_REQUIRED')
    if (not isinstance(order,list) or len(order)!=3 or len(set(order))!=3
            or any(alias not in {r['sample'] for r in inventory} for alias in order)):
        raise ProbeStop('EXACT_THREE_UNIQUE_SELECTED_TARGETS_REQUIRED')
    return BatchGrant(config)


def fsync_directory(path):
    descriptor=os.open(path,os.O_RDONLY)
    try:os.fsync(descriptor)
    finally:os.close(descriptor)


class BatchJournal:
    def __init__(self,path,order):
        self.path=Path(path)
        self.data=dict(schema='koe-p0-batch-result-v1',status='STARTED',stage='STARTED',
                       target_order=list(order),current_target=None,recording_state='unknown',
                       human_stop_confirmed=False,playback_or_decode_checked=False,
                       unselected_downloads_allowed=False,items={})
        for alias in order:
            self.data['items'][alias]=dict(download_request_attempted=False,download_request_sent=False,
                transfer_validated=False,local_copy_saved=False,audio_downloaded=False,retention={})
    def update(self,**values):
        self.data.update(values)
        self.data['updated_at']=datetime.now().astimezone().isoformat()
        self.data['saved_count']=sum(r['local_copy_saved'] for r in self.data['items'].values())
        temporary=self.path.with_suffix('.part')
        with open(temporary,'w',encoding='utf-8') as stream:
            os.chmod(temporary,0o600)
            json.dump(self.data,stream,ensure_ascii=True,indent=2)
            stream.write('\n');stream.flush();os.fsync(stream.fileno())
        os.replace(temporary,self.path)
        fsync_directory(self.path.parent)
    def stage(self,stage):self.update(stage=stage)
    def target(self,alias,claim):return TargetJournal(self,alias,claim)


class TargetJournal:
    def __init__(self,parent,alias,claim):
        if alias not in parent.data['items']:raise ProbeStop('UNSELECTED_TARGET_BLOCKED')
        self.parent=parent;self.alias=alias;self.claim=Path(claim)
    @property
    def data(self):return self.parent.data['items'][self.alias]
    def update(self,**values):
        # SingleTargetCard consumes its exclusive claim before calling update,
        # and calls update before the BLE write. Make that claim directory durable.
        if values.get('download_request_attempted') is True:fsync_directory(self.claim.parent)
        self.data.update(values)
        self.parent.update(current_target=self.alias,stage=values.get('stage',self.parent.data['stage']))
    def stage(self,stage):self.update(stage=stage)


class EightCountMixin:
    async def storage_count(self,**kwargs):
        count=await super().storage_count(**kwargs)
        if count!=8:raise ProbeStop('BATCH_INDEPENDENT_COUNT_CHANGED_STOP')
        return count


class BatchReadOnlyCard(EightCountMixin,ReadOnlyCard):
    pass


class BatchTargetCard(EightCountMixin,SingleTargetCard):
    def __init__(self,*,allowed_row,**kwargs):
        super().__init__(**kwargs)
        self._allowed_identity=(allowed_row['name'],allowed_row['time'],allowed_row['size'])
    def arm(self,row,*,human_stop_confirmed):
        if (row['name'],row['time'],row['size'])!=self._allowed_identity:
            raise ProbeStop('UNSELECTED_TARGET_BLOCKED')
        return super().arm(row,human_stop_confirmed=human_stop_confirmed)


def windows_only(snapshot):
    return [{key:item[key] for key in ('request','independent_device_count','parsed_unique',
             'duplicates_with_prior','new_unique','response_index_groups','error') if key in item}
            for item in getattr(snapshot,'pagination_evidence',())]


def is_full_eight(snapshot):
    public=snapshot.public()
    requests=[tuple(item.get('request',())) for item in getattr(snapshot,'pagination_evidence',())]
    return (snapshot.firmware=='0.2.5' and snapshot.storage_count==8 and len(snapshot.records)==8
            and public.get('complete_by_storage_count') is True
            and requests==[(1,5),(6,8)]
            and not public.get('pagination',{}).get('contradiction',False))


def checked_retention(snapshot,bindings):
    result=retention_summary(snapshot,bindings,8)
    full=is_full_eight(snapshot)
    result['coverage_proven']=full
    result['windows']=windows_only(snapshot)
    if not full:
        result['baseline_unchanged']=False
        result['samples']={alias:('present' if state=='present' else 'unconfirmed') for alias,state in result['samples'].items()}
    return result


async def complete_list(sessions,journal,*,first=None):
    # Only the two real-validated windows are authorized for this batch. The
    # common reader's optional boundary hypothesis must not cause a third link.
    limit=1 if first is not None else 2
    opened=0
    @asynccontextmanager
    async def bounded():
        nonlocal opened
        if opened>=limit:raise ProbeStop('BATCH_ONLY_TWO_VERIFIED_WINDOWS_ALLOWED')
        opened+=1
        async with sessions.readonly() as card:yield card
    def progress(stage):journal.stage(stage)
    return await collect_pages(bounded,first=first,device_binding=sessions.device,progress=progress)


async def execute_batch(grant,sessions,destination,journal):
    if grant.config.get('human_confirmed_recording_stopped') is not True:
        raise ProbeStop('EXPLICIT_HUMAN_STOP_REQUIRED')
    if len(grant.order)!=3 or len(set(grant.order))!=3 or len(grant.inventory)!=8:
        raise ProbeStop('EXACT_THREE_OF_EIGHT_GRANT_REQUIRED')
    journal.update(phase='A',stage='READING_COMPLETE_INITIAL_A',human_stop_confirmed=True)
    current=await complete_list(sessions,journal)
    if not is_full_eight(current):raise ProbeStop('INITIAL_A_NOT_COMPLETE_STOP')
    bindings=bind_live_target(grant,current)
    sessions.bind(bindings,grant.order)
    initial=checked_retention(current,bindings)
    journal.update(initial_A=initial,source_verification='exact_baseline_time_size_then_live_raw_name_binding',
                   local_directory=str(destination))

    for position,alias in enumerate(grant.order):
        item=journal.data['items'][alias]
        claim=sessions.claim_path(alias)
        target_journal=journal.target(alias,claim)
        item['retention']['A']=checked_retention(current,bindings)
        item['A_reused_previous_C']=position>0
        journal.update(current_target=alias,phase='A',stage='A_VERIFIED')
        if not item['retention']['A']['baseline_unchanged']:
            journal.update(status='STOPPED_A_MISMATCH');return
        transfer_or_receive_failure=None
        first_after=None
        try:
            journal.update(phase='B',stage='CONNECTING_ONE_SELECTED_TARGET')
            async with sessions.download(alias,target_journal) as card:
                card.arm(bindings[alias],human_stop_confirmed=True)
                raw=await card.download(bindings[alias]['name'],expected_size=bindings[alias]['size'])
                target_journal.update(transfer_validated=True,stage='ATOMIC_SAVE_SELECTED_FILE')
                saved=save_validated(raw,destination)
                target_journal.update(local_copy_saved=True,audio_downloaded=True,local_copy=saved)
                if not saved.get('directory_synced',False):raise ProbeStop('LOCAL_DIRECTORY_SYNC_UNCONFIRMED_STOP')
                if card.err is not None or (card.dl is not None and card.dl.error):
                    raise ProbeStop('LATE_TRANSFER_ERROR_STOP')
                target_journal.stage('B_FIRST_WINDOW_SAME_DOWNLOAD_SESSION')
                first_after=await card.snapshot()
                assert_transfer_clean(card)
            after=await complete_list(sessions,journal,first=first_after)
            summary=checked_retention(after,bindings)
            item['retention']['B']=summary
            item['B_first_window_same_download_session']=True
            journal.update(stage='B_COMPLETE_OBSERVED')
            if not summary['baseline_unchanged']:
                item['failure']='B_RETENTION_OR_COVERAGE_CHANGED_STOP'
                journal.update(status='STOPPED_B_RETENTION_CHANGED');return
        except Exception as exc:
            transfer_or_receive_failure=safe_reason(exc)
            item['failure']=transfer_or_receive_failure
            journal.update(stage='FAILED_NO_DOWNLOAD_RETRY')
            if not item['download_request_attempted']:
                journal.update(status='STOPPED_BEFORE_DOWNLOAD_WRITE');return

        # Success: required C. Failed reception: at most one fresh read-only C
        # check, then stop the whole batch regardless of the observed retention.
        journal.update(phase='C',stage='RECONNECT_COMPLETE_READ_ONLY_C')
        try:
            reconnected=await complete_list(sessions,journal)
            summary=checked_retention(reconnected,bindings)
            item['retention']['C']=summary
            journal.update(stage='C_OBSERVED')
        except Exception as exc:
            item['retention_failure']=safe_reason(exc)
            journal.update(status='STOPPED_C_UNCONFIRMED');return
        if transfer_or_receive_failure:
            journal.update(status='STOPPED_DOWNLOAD_OR_B_FAILURE_RETENTION_OBSERVED');return
        if not summary['baseline_unchanged']:
            journal.update(status='STOPPED_C_RETENTION_CHANGED');return
        item['status']='SUCCESS_RETENTION_MATCH'
        current=reconnected
        journal.update(stage='TARGET_FINISHED')
    journal.update(status='SUCCESS_ALL_THREE_RETENTION_MATCH',stage='FINISHED',phase='C')


class LiveBatchSessions:
    def __init__(self,candidate,run_dir,journal,order):
        self.candidate=candidate;self.device=candidate.device
        self.run_dir=Path(run_dir);self.journal=journal;self.order=tuple(order)
        self.bindings=None
    def bind(self,bindings,order):
        if tuple(order)!=self.order or self.bindings is not None:raise ProbeStop('BATCH_BINDING_CHANGED')
        self.bindings={alias:dict(bindings[alias]) for alias in self.order}
    def claim_path(self,alias):
        if alias not in self.order:raise ProbeStop('UNSELECTED_TARGET_BLOCKED')
        return self.run_dir/'claims'/(str(self.order.index(alias)+1)+'-'+alias+'.claim')
    @asynccontextmanager
    async def connected(self,card):
        try:
            key=owner_credential()
            await asyncio.wait_for(card.connect_device(self.device,key,
                manufacturer_data=self.candidate.manufacturer_data),timeout=30)
            key=None
            yield card
        finally:
            key=None
            await asyncio.wait_for(card.close(),timeout=8)
    @asynccontextmanager
    async def readonly(self):
        async with self.connected(BatchReadOnlyCard(progress=self.journal.stage)) as card:yield card
    @asynccontextmanager
    async def download(self,alias,target_journal):
        if alias not in self.order or self.bindings is None:raise ProbeStop('UNSELECTED_TARGET_BLOCKED')
        card=BatchTargetCard(allowed_row=self.bindings[alias],progress=target_journal.stage,
                             claim_path=self.claim_path(alias),journal=target_journal)
        async with self.connected(card) as connected:yield connected


async def live_run(grant,run_dir,journal):
    owner_credential()  # Fail before scanning; no source-file credential fallback.
    selected=[r for r in grant.inventory if r['sample'] in grant.order]
    journal.stage('PRIVATE_BATCH_OUTPUT_PREFLIGHT')
    destination=prepare_output(grant.config['output_root'],sum(r['bytes'] for r in selected),grant.grant_id)
    journal.update(local_directory=str(destination),stage='SCANNING_WAITING_FOR_OS_BLUETOOTH_PERMISSION')
    # Includes first-use OS authorization, not just the 8-second radio window.
    candidate=await asyncio.wait_for(discover_unique(),timeout=180)
    sessions=LiveBatchSessions(candidate,run_dir,journal,grant.order)
    await execute_batch(grant,sessions,destination,journal)


def app_main(config_path,result_path,expected_digest):
    os.umask(0o077)
    run_dir=Path(config_path).parent;claims=run_dir/'claims'
    if any(claims.glob('*.claim')):return 3
    with open(run_dir/'active.lock','a+b') as lock:
        try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:return 3
        if any(claims.glob('*.claim')):return 3
        result=Path(result_path)
        if result.exists():
            try:
                old,_=read_private_json(result)
                entries=old['items']
                if len(entries)!=3 or any(r.get('download_request_attempted') is not False or r.get('download_request_sent') is not False for r in entries.values()):return 3
            except Exception:return 3
            archive_copy(result,run_dir,'pre-download-history-')
        journal=None
        try:
            grant=load_batch_grant(config_path,expected_digest)
            journal=BatchJournal(result_path,grant.order)
            journal.update(human_stop_confirmed=True,stage='HUMAN_STOP_AND_ORDERED_GRANT_VERIFIED')
            asyncio.run(live_run(grant,run_dir,journal))
            return 0 if journal.data['status']=='SUCCESS_ALL_THREE_RETENTION_MATCH' else 3
        except BaseException as exc:
            if journal is None:
                # Config can fail before aliases are trusted; no targets or keys
                # are echoed, and no device operation has been attempted.
                temporary=result.with_suffix('.part')
                with open(temporary,'w',encoding='utf-8') as stream:
                    os.chmod(temporary,0o600)
                    json.dump(dict(schema='koe-p0-batch-result-v1',status='BLOCKED_BEFORE_BLE',failure=safe_reason(exc),
                                   any_download_attempted=False),stream)
                os.replace(temporary,result)
            else:journal.update(status='BLOCKED',failure=safe_reason(exc))
            return 3
