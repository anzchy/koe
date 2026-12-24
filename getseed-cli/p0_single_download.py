"""One local, explicitly selected download. No automatic retry or other targets.

The separate read-only app and its protections are not modified. Human stop
confirmation is an independent gate, never a fabricated device state.
"""
import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import time
import uuid
from result_history import archive_copy

from getseed import Card, C_DOWNLOAD, C_FILE_SIZE, C_DATA, C_DONE, C_ERR
from p0_readonly import ReadOnlyCard, ProbeStop, discover_unique, owner_credential
from validation import ValidationError, normalize_recording_time, validate_name, validate_ogg


def canonical_public_time(value):
    if not isinstance(value,str) or not re.fullmatch(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}',value):
        raise ProbeStop('INVALID_BASELINE_TIME')
    return normalize_recording_time(value.replace('T',' '))


def checked_inventory(payload):
    if (payload.get('schema')!='koe-p0-list-v1' or payload.get('status')!='LIST_OBSERVED'
            or payload.get('firmware')!='0.2.5' or payload.get('audio_downloaded') is not False
            or payload.get('download_authorized') is not False
            or payload.get('complete_by_storage_count') is not True):
        raise ProbeStop('BASELINE_NOT_VERIFIED_READ_ONLY_OBSERVATION')
    count=payload.get('storage_count')
    samples=payload.get('samples')
    if (type(count) is not int or count<=0 or not isinstance(samples,list)
            or payload.get('list_count')!=count or len(samples)!=count):
        raise ProbeStop('BASELINE_COUNT_MISMATCH')
    result=[]
    for row in samples:
        alias=row.get('sample')
        size=row.get('bytes')
        if not isinstance(alias,str) or not re.fullmatch(r'S[0-9]{3}',alias) or type(size) is not int or size<=0:
            raise ProbeStop('INVALID_BASELINE_SAMPLE')
        result.append(dict(sample=alias,time=canonical_public_time(row.get('recorded_at')),bytes=size))
    if len({r['sample'] for r in result})!=count or len({(r['time'],r['bytes']) for r in result})!=count:
        raise ProbeStop('AMBIGUOUS_BASELINE_TARGET')
    return sorted(result,key=lambda r:r['sample'])


def grant_digest(config):
    immutable={key:config[key] for key in ('schema','grant_id','baseline_path','baseline_sha256',
                'inventory','target_alias','output_root','download_authorized')}
    return hashlib.sha256(json.dumps(immutable,sort_keys=True,separators=(',',':')).encode()).hexdigest()


def read_private_json(path):
    flags=os.O_RDONLY|getattr(os,'O_NOFOLLOW',0)
    descriptor=os.open(path,flags)
    with os.fdopen(descriptor,'rb') as stream:
        info=os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid!=os.getuid() or info.st_mode & 0o077:
            raise ProbeStop('LOCAL_CONFIG_NOT_PRIVATE_REGULAR_OWNER_FILE')
        raw=stream.read(1024*1024+1)
    if len(raw)>1024*1024:
        raise ProbeStop('LOCAL_CONFIG_TOO_LARGE')
    return json.loads(raw.decode('utf-8')),hashlib.sha256(raw).hexdigest()


@dataclass(frozen=True)
class Grant:
    config: dict = field(repr=False)
    @property
    def inventory(self): return self.config['inventory']
    @property
    def target(self):
        return next(r for r in self.inventory if r['sample']==self.config['target_alias'])
    @property
    def grant_id(self): return self.config['grant_id']


def load_grant(config_path, expected_digest, *, now=None):
    config,_=read_private_json(config_path)
    if config.get('schema')!='koe-p0-single-grant-v1' or grant_digest(config)!=expected_digest:
        raise ProbeStop('SINGLE_TARGET_GRANT_CHANGED')
    if config.get('download_authorized') is not True:
        raise ProbeStop('EXPLICIT_SINGLE_DOWNLOAD_AUTHORIZATION_REQUIRED')
    if config.get('human_confirmed_recording_stopped') is not True:
        raise ProbeStop('HUMAN_STOP_RECORDING_CONFIRMATION_REQUIRED')
    value=config.get('human_confirmed_at')
    try:
        confirmed=datetime.fromisoformat(value)
        if confirmed.tzinfo is None: raise ValueError()
        age=((now or datetime.now(timezone.utc))-confirmed).total_seconds()
        if not 0<=age<=600: raise ValueError()
    except (TypeError,ValueError):
        raise ProbeStop('RECENT_HUMAN_STOP_CONFIRMATION_REQUIRED') from None
    baseline,digest=read_private_json(config['baseline_path'])
    if digest!=config['baseline_sha256'] or checked_inventory(baseline)!=config['inventory']:
        raise ProbeStop('VERIFIED_BASELINE_CHANGED')
    if len([r for r in config['inventory'] if r['sample']==config['target_alias']])!=1:
        raise ProbeStop('UNIQUE_TARGET_REQUIRED')
    return Grant(config)


def bind_live_target(grant,snapshot):
    if (snapshot.firmware!='0.2.5' or snapshot.storage_count!=len(grant.inventory)
            or len(snapshot.records)!=snapshot.storage_count):
        raise ProbeStop('LIVE_A_COUNT_OR_FIRMWARE_MISMATCH')
    by_metadata={}
    for row in snapshot.records:
        by_metadata.setdefault((row['time'],row['size']),[]).append(row)
    if set(by_metadata)!={(r['time'],r['bytes']) for r in grant.inventory}:
        raise ProbeStop('LIVE_A_INVENTORY_MISMATCH')
    if any(len(rows)!=1 for rows in by_metadata.values()):
        raise ProbeStop('LIVE_A_TARGET_NOT_UNIQUE')
    bindings={r['sample']:dict(by_metadata[(r['time'],r['bytes'])][0]) for r in grant.inventory}
    return bindings


def retention_summary(snapshot,bindings,expected_count):
    identities={(r['name'],r['time'],r['size']) for r in snapshot.records}
    complete=snapshot.storage_count==len(snapshot.records)
    states={}
    for alias,row in bindings.items():
        present=(row['name'],row['time'],row['size']) in identities
        states[alias]='present' if present else ('not_listed' if complete else 'unconfirmed')
    unchanged=(complete and snapshot.storage_count==expected_count
               and len(identities)==len(bindings) and all(s=='present' for s in states.values()))
    return dict(device_count=snapshot.storage_count,parsed_count=len(snapshot.records),
                count_matched=complete,baseline_unchanged=unchanged,samples=states)


class Journal:
    def __init__(self,path):
        self.path=Path(path)
        self.data=dict(schema='koe-p0-single-result-v1',status='STARTED',stage='STARTED',
                       download_request_attempted=False,download_request_sent=False,
                       transfer_validated=False,local_copy_saved=False,audio_downloaded=False,
                       recording_state='unknown',human_stop_confirmed=False,retention={})
    def update(self,**values):
        self.data.update(values)
        self.data['updated_at']=datetime.now().astimezone().isoformat()
        temporary=self.path.with_suffix('.part')
        with open(temporary,'w',encoding='utf-8') as stream:
            os.chmod(temporary,0o600)
            json.dump(self.data,stream,ensure_ascii=True,indent=2)
            stream.write('\n');stream.flush();os.fsync(stream.fileno())
        os.replace(temporary,self.path)
    def stage(self,stage): self.update(stage=stage)


def consume_once(path):
    try:
        descriptor=os.open(path,os.O_WRONLY|os.O_CREAT|os.O_EXCL,0o600)
    except FileExistsError:
        raise ProbeStop('DOWNLOAD_ATTEMPT_ALREADY_CONSUMED') from None
    with os.fdopen(descriptor,'wb') as stream:
        stream.write(b'single download write attempted; never retry\n')
        stream.flush();os.fsync(stream.fileno())


def assert_transfer_clean(card):
    """A saved copy remains valid, but a poisoned session cannot pass retention."""
    if (getattr(card,'protocol_error',None) or getattr(card,'err',None) is not None
            or getattr(card,'device_error_seen',False) or getattr(card,'unexpected_transfer',False)
            or (getattr(card,'dl',None) is not None and card.dl.error)):
        raise ProbeStop('TRANSFER_SESSION_ERROR_STOP')


class SingleTargetCard(ReadOnlyCard):
    def __init__(self,*,progress=None,claim_path,journal):
        super().__init__(progress=progress)
        self.claim_path=Path(claim_path)
        self.journal=journal
        self._armed=None
        self._used=False
        self.unexpected_transfer=False
        self.device_error_seen=False

    def arm(self,row,*,human_stop_confirmed):
        self._check_protocol()
        if (not human_stop_confirmed or not self.authed or self.firmware!='0.2.5'
                or self.err is not None or self.device_error_seen or self.unexpected_transfer or self._armed is not None):
            raise ProbeStop('SINGLE_DOWNLOAD_GATE_NOT_SATISFIED')
        validate_name(row['name'])
        self._armed=(row['name'],row['size'])

    async def send(self,cmd,body=b''):
        if cmd!=C_DOWNLOAD:
            if self.device_error_seen or self.unexpected_transfer:
                raise ProbeStop('DEVICE_ERROR_OR_UNEXPECTED_TRANSFER_STOP')
            return await super().send(cmd,body)
        self._check_protocol()
        if (not self.authed or self.firmware!='0.2.5' or self.err is not None or self.device_error_seen or self.unexpected_transfer
                or self._used or self._armed is None
                or body!=bytes(4)+self._armed[0].encode('utf-8')):
            raise ProbeStop('EXACT_SINGLE_DOWNLOAD_SEND_BLOCKED')
        consume_once(self.claim_path)
        self._used=True
        self.journal.update(download_request_attempted=True,download_request_sent=None,
                            stage='DOWNLOAD_WRITE_ATTEMPTED')
        await Card.send(self,cmd,body)
        self.journal.update(download_request_sent=True,stage='DOWNLOAD_RECEIVING')

    async def download(self,name,*,expected_size=None,timeout_s=10.0):
        if self._armed!=(name,expected_size) or self._used:
            raise ProbeStop('ONLY_EXACT_ARMED_TARGET_ALLOWED')
        return await Card.download(self,name,timeout_s=timeout_s,expected_size=expected_size)

    def _dispatch(self,cmd,body):
        if cmd==C_ERR:
            self.device_error_seen=True
        if cmd in (C_FILE_SIZE,C_DATA,C_DONE) and (self.dl is None or self.dl.done):
            self.unexpected_transfer=True
        super()._dispatch(cmd,body)

    async def snapshot(self,**kwargs):
        assert_transfer_clean(self)
        result=await super().snapshot(**kwargs)
        assert_transfer_clean(self)
        return result

    async def close(self):
        error=None
        await asyncio.sleep(0)  # Observe already queued callbacks before disconnect.
        try:
            assert_transfer_clean(self)
        except ProbeStop as exc:
            error=exc
        try:
            await super().close()
        finally:
            await asyncio.sleep(0)
            try:
                assert_transfer_clean(self)
            except ProbeStop as exc:
                error=exc
        if error is not None:
            raise error


def prepare_output(root,size,grant_id,*,expected_root=None):
    root=Path(root).expanduser()
    allowed=Path(expected_root) if expected_root is not None else Path.home()/'GetSeed'
    if root!=allowed or root.is_symlink():
        raise ProbeStop('PRIVATE_LOCAL_OUTPUT_ROOT_REQUIRED')
    root.mkdir(mode=0o700,parents=True,exist_ok=True)
    if not root.is_dir() or root.stat().st_uid!=os.getuid() or root.stat().st_mode & 0o022:
        raise ProbeStop('OUTPUT_ROOT_NOT_SAFE_OWNER_DIRECTORY')
    # A permission wait/no-card launch has not spent the download grant. A safe
    # manual restart must use a fresh directory, never its previous preflight dir.
    destination=root/('koe-p0-'+grant_id+'-'+uuid.uuid4().hex)
    destination.mkdir(mode=0o700,exist_ok=False)
    os.chmod(destination,0o700)
    if shutil.disk_usage(destination).free < size*3+65536:
        raise ProbeStop('INSUFFICIENT_LOCAL_DISK_SPACE')
    probe=destination/'.write-check'
    with open(probe,'xb') as stream:
        stream.write(b'local disk check');stream.flush();os.fsync(stream.fileno())
    probe.unlink()
    return destination


def save_validated(raw,destination):
    validate_ogg(raw)
    digest=hashlib.sha256(raw).hexdigest()
    final=Path(destination)/(str(uuid.uuid4())+'.ogg')
    temporary=final.with_suffix('.part')
    try:
        with open(temporary,'xb') as stream:
            os.chmod(temporary,0o600)
            stream.write(raw);stream.flush();os.fsync(stream.fileno())
        if hashlib.sha256(temporary.read_bytes()).hexdigest()!=digest:
            raise ProbeStop('LOCAL_READBACK_HASH_MISMATCH')
        os.link(temporary,final)  # Atomic publish; never replaces an existing path.
        temporary.unlink()
        directory_synced=True
        try:
            descriptor=os.open(destination,os.O_RDONLY)
            try: os.fsync(descriptor)
            finally: os.close(descriptor)
        except OSError:
            directory_synced=False  # Published validated copy is never removed.
        return dict(path=str(final),bytes=len(raw),sha256=digest,directory_synced=directory_synced)
    finally:
        if temporary.exists(): temporary.unlink()


def safe_reason(exc):
    if isinstance(exc,ProbeStop): return exc.code
    if isinstance(exc,ValidationError): return 'STRICT_TRANSFER_OR_LIST_VALIDATION_FAILED'
    if isinstance(exc,TimeoutError): return 'OPERATION_TIMEOUT_NO_RETRY'
    if isinstance(exc,OSError): return 'LOCAL_OR_TRANSPORT_OS_ERROR'
    return 'CONTROLLED_OPERATION_FAILED'


async def execute(grant,session_factory,destination,journal):
    if grant.config.get('human_confirmed_recording_stopped') is not True:
        raise ProbeStop('HUMAN_STOP_RECORDING_CONFIRMATION_REQUIRED')
    journal.update(phase='A',stage='A_READ_BEFORE')
    async with session_factory() as card:
        before=await card.snapshot()
        if card.err is not None or getattr(card,'unexpected_transfer',False):
            raise ProbeStop('DEVICE_ERROR_BEFORE_DOWNLOAD')
        bindings=bind_live_target(grant,before)
    journal.data['retention']['A']=retention_summary(before,bindings,len(grant.inventory))
    journal.update(stage='A_VERIFIED',human_stop_confirmed=True,
                   source_verification='owner_authentication_and_exact_baseline_time_size_inventory',
                   raw_names_bound_in_live_A=True)
    selected=bindings[grant.config['target_alias']]
    transfer_error=None
    try:
        journal.update(phase='B',stage='B_CONNECTING')
        async with session_factory() as card:
            journal.stage('B_AUTHENTICATED_SINGLE_TARGET')
            card.arm(selected,human_stop_confirmed=True)
            raw=await card.download(selected['name'],expected_size=selected['size'])
            journal.update(transfer_validated=True,stage='LOCAL_ATOMIC_SAVE')
            saved=save_validated(raw,destination)
            journal.update(local_copy_saved=True,audio_downloaded=True,local_copy=saved)
            if card.err is not None or (card.dl is not None and card.dl.error):
                raise ProbeStop('LATE_TRANSFER_ERROR_BEFORE_B_LIST')
            journal.stage('B_READ_AFTER')
            after=await card.snapshot()
            assert_transfer_clean(card)
            summary=retention_summary(after,bindings,len(grant.inventory))
            journal.data['retention']['B']=summary
            journal.update(stage='B_OBSERVED')
            if not summary['baseline_unchanged']:
                journal.update(status='RETENTION_CHANGED_STOP',stage='STOPPED_AFTER_B')
                return
    except Exception as exc:
        transfer_error=safe_reason(exc)
        journal.update(download_or_B_failure=transfer_error,stage='B_FAILED_NO_DOWNLOAD_RETRY')
        if not journal.data['download_request_attempted']:
            raise
    # A poisoned receive stream is never reused. Only one fresh C session may
    # observe retention after a failed attempt; no second download is possible.
    journal.update(phase='C',stage='C_RECONNECT_READ_ONLY')
    try:
        async with session_factory() as card:
            reconnected=await card.snapshot()
            summary=retention_summary(reconnected,bindings,len(grant.inventory))
            journal.data['retention']['C']=summary
        if transfer_error:
            status='DOWNLOAD_OR_B_FAILED_RETENTION_OBSERVED'
        else:
            status='SUCCESS_RETENTION_MATCH' if summary['baseline_unchanged'] else 'RETENTION_CHANGED_STOP'
        journal.update(status=status,stage='FINISHED')
    except Exception as exc:
        journal.update(status='RETENTION_UNCONFIRMED_STOP',stage='C_FAILED',retention_failure=safe_reason(exc))


class LiveSessions:
    def __init__(self,candidate,claim,journal):
        self.candidate=candidate
        self.claim=claim
        self.journal=journal
    @asynccontextmanager
    async def __call__(self):
        card=SingleTargetCard(progress=self.journal.stage,claim_path=self.claim,journal=self.journal)
        try:
            key=owner_credential()
            await asyncio.wait_for(card.connect_device(self.candidate.device,key,
                manufacturer_data=self.candidate.manufacturer_data),timeout=25)
            key=None
            yield card
        finally:
            key=None
            await asyncio.wait_for(card.close(),timeout=8)


async def live_run(grant,run_dir,journal):
    owner_credential()  # Fail before scanning; no source-file credential fallback.
    journal.stage('LOCAL_OUTPUT_PREFLIGHT')
    destination=prepare_output(grant.config['output_root'],grant.target['bytes'],grant.grant_id)
    journal.stage('SCANNING_UNIQUE_OWNER_CANDIDATE')
    candidate=await asyncio.wait_for(discover_unique(),timeout=35)
    sessions=LiveSessions(candidate,Path(run_dir)/'download.claim',journal)
    await execute(grant,sessions,destination,journal)


def app_main(config_path,result_path,expected_digest):
    run_dir=Path(config_path).parent
    os.umask(0o077)
    # A consumed or concurrent run cannot overwrite its original evidence.
    if (run_dir/'download.claim').exists(): return 3
    with open(run_dir/'active.lock','a+b') as lock:
        try: fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError: return 3
        if (run_dir/'download.claim').exists(): return 3
        previous=Path(result_path)
        if previous.exists():
            try:
                old,_=read_private_json(previous)
            except Exception:
                return 3
            if old.get('download_request_attempted') is not False or old.get('download_request_sent') is not False:
                return 3
            archive_copy(previous,run_dir,'pre-download-history-')
        journal=Journal(result_path)
        try:
            journal.stage('VERIFYING_LOCAL_SINGLE_TARGET_GRANT')
            grant=load_grant(config_path,expected_digest)
            journal.update(human_stop_confirmed=True,stage='HUMAN_CONFIRMATION_VERIFIED')
            asyncio.run(live_run(grant,run_dir,journal))
            return 0 if journal.data['status']=='SUCCESS_RETENTION_MATCH' else 3
        except BaseException as exc:
            journal.update(status='BLOCKED',failure=safe_reason(exc))
            return 3
