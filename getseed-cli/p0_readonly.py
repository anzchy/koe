"""P0-B: normal owner authentication, read-only listing, redacted results.

The live entry has no download capability. Retention orchestration is exercised
with synthetic transports; an explicit authorization gate precedes its B phase.
"""
import ast
import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import time
import uuid
from types import MappingProxyType

from getseed import (Card, CH_NOTIFY, CH_DAT_N, COMPANY_ID, C_STORAGE, C_LIST, C_STATUS,
                     C_DEV_TIME, iter_frames)
from validation import ValidationError, validate_name, validate_ogg, parse_list, normalize_recording_time

OWNER_CLIENT = Path(__file__).resolve().with_name('getseed.py')
FIRMWARE_CHAR = '00002a26-0000-1000-8000-00805f9b34fb'
READ_ONLY_COMMANDS = frozenset((C_STORAGE, C_LIST, C_STATUS, C_DEV_TIME))
LIST_PAGE_SIZE = 5
LIST_MAX_PAGES = 4
LIST_MAX_COUNT = LIST_PAGE_SIZE * LIST_MAX_PAGES
LIST_REQUESTS = frozenset((start, end) for start in range(1, LIST_MAX_COUNT + 1)
                          for end in range(start, min(LIST_MAX_COUNT, start + LIST_PAGE_SIZE - 1) + 1))


class ProbeStop(Exception):
    """Fixed public codes only. Never carry an underlying exception payload."""
    def __init__(self, code):
        self.code = code
        super().__init__(code)


def owner_credential(*, use_owner_client=False, environ=None, owner_path=OWNER_CLIENT):
    """Read explicit config, or the one authorized constant, inside this process.

    Never import/execute the old client, load .env, or return a key in a result.
    """
    environment = os.environ if environ is None else environ
    key = environment.get('GETSEED_AUTH_KEY')
    if not key and use_owner_client:
        try:
            # Isolated embedded Python may default to ASCII under the C locale.
            # The existing owner source is UTF-8; never let locale choose its codec.
            tree = ast.parse(owner_path.read_text(encoding='utf-8'))
            for node in tree.body:
                if (isinstance(node, ast.Assign)
                    and any(isinstance(t, ast.Name) and t.id == 'DEFAULT_AUTH_KEY_HEX'
                            for t in node.targets)
                    and isinstance(node.value, ast.Constant)
                    and isinstance(node.value.value, str)):
                    key = node.value.value
                    break
        except FileNotFoundError:
            raise ProbeStop('OWNER_CONFIG_NOT_FOUND') from None
        except PermissionError:
            raise ProbeStop('OWNER_CONFIG_PERMISSION_DENIED') from None
        except IsADirectoryError:
            raise ProbeStop('OWNER_CONFIG_IS_DIRECTORY') from None
        except OSError:
            raise ProbeStop('OWNER_CONFIG_IO_ERROR') from None
        except UnicodeError:
            raise ProbeStop('OWNER_CONFIG_UNICODE_ERROR') from None
        except SyntaxError:
            raise ProbeStop('OWNER_CONFIG_SYNTAX_ERROR') from None
    if not isinstance(key, str) or not re.fullmatch(r'[0-9a-fA-F]{32}', key.strip()):
        raise ProbeStop('EXPLICIT_OWNER_CREDENTIAL_REQUIRED')
    return key.strip()


async def discover_unique(*, scanner=None, timeout=8.0):
    if scanner is None:
        from bleak import BleakScanner
        scanner = BleakScanner
    results = await scanner.discover(timeout=timeout, return_adv=True)
    candidates = [(d, adv) for d, adv in results.values()
                  if (d.name or adv.local_name or '').startswith('Get-')]
    if not candidates:
        raise ProbeStop('NO_GETSEED_CANDIDATE')
    if len(candidates) != 1:
        raise ProbeStop('MULTIPLE_GETSEED_CANDIDATES')
    device, advertisement = candidates[0]
    return Candidate(device, dict(getattr(advertisement, 'manufacturer_data', {})))


@dataclass(frozen=True)
class Candidate:
    device: object = field(repr=False)
    manufacturer_data: dict = field(repr=False)


def advertisement_firmware(manufacturer_data):
    evidence = dict(source='advertisement', status='absent', version=None,
                    response_count=0, response_sizes=[])
    if not manufacturer_data:
        return evidence
    if COMPANY_ID not in manufacturer_data:
        evidence['status'] = 'unrecognized_manufacturer'
        return evidence
    payload = manufacturer_data[COMPANY_ID]
    evidence['response_count'] = 1
    if not isinstance(payload, (bytes, bytearray)):
        evidence['status'] = 'invalid_layout'
        return evidence
    evidence['response_sizes'] = [len(payload)]
    # Bleak excludes the public u16 company identifier from this payload.
    # Recorded layout: six identity bytes, two zero reserved bytes, two version bytes.
    if len(payload) not in (10, 11):
        evidence['status'] = 'invalid_layout'
        return evidence
    reserved = len(payload) - 8
    evidence['reserved_bytes'] = reserved
    if payload[6:6+reserved] != bytes(reserved):
        evidence['status'] = 'invalid_layout'
        return evidence
    evidence['version'] = f'0.{payload[-2]}.{payload[-1]}'
    evidence['status'] = 'supported' if evidence['version'] == '0.2.5' else 'unsupported'
    if len(payload) == 11:
        evidence['status'] = 'requires_pair_verification'
    return evidence


def firmware_structure(manufacturer_data, plain):
    """Two explicit structural hypotheses only; never search for byte patterns.

    Only the version-at-end model may qualify, after same-peripheral field
    comparison. The version-then-status model is diagnostic and never accepted.
    No identities, status bytes or original packets leave this function.
    """
    payload = (manufacturer_data or {}).get(COMPANY_ID)
    packets = [p for p in plain if p and p[0] == 0x81]
    result = dict(manufacturer_matched=COMPANY_ID in (manufacturer_data or {}),
                  layouts=[], extended_layout_verified=False)
    if not isinstance(payload, (bytes, bytearray)) or len(payload) not in (10, 11):
        return result
    models = [('version_at_end', len(payload)-8)]
    if len(payload) == 11:
        models.append(('version_then_status_diagnostic_only', 2))
    valid_packets = bool(packets) and all(len(p) == 16 for p in packets)
    for model, reserved in models:
        adv_start = 6 + reserved
        info_start = adv_start + 1
        adv_version = bytes(payload[adv_start:adv_start+2])
        info_versions = {bytes(p[info_start:info_start+2]) for p in packets if len(p) == 16}
        summary = dict(layout=model, advertisement_reserved_bytes=reserved,
                       device_info_reserved_bytes=reserved,
                       device_info_layout_matches=valid_packets,
                       identity_fields_match=valid_packets and all(p[1:7] == payload[:6] for p in packets),
                       shared_fields_match=valid_packets and all(p[1:1+len(payload)] == payload for p in packets),
                       advertisement_reserved_zero=payload[6:6+reserved] == bytes(reserved),
                       device_info_reserved_zero=valid_packets and all(p[7:7+reserved] == bytes(reserved) for p in packets),
                       advertised_version_candidate=f'0.{adv_version[0]}.{adv_version[1]}',
                       device_info_version_candidates=sorted(f'0.{v[0]}.{v[1]}' for v in info_versions),
                       version_fields_match=valid_packets and info_versions == {adv_version})
        result['layouts'].append(summary)
        if (len(payload) == 11 and model == 'version_at_end'
                and summary['device_info_layout_matches'] and summary['identity_fields_match']
                and summary['shared_fields_match'] and summary['advertisement_reserved_zero']
                and summary['device_info_reserved_zero'] and summary['version_fields_match']
                and adv_version == b'\x02\x05'):
            result['extended_layout_verified'] = True
    return result


def device_info_firmware(plain, *, reserved_bytes=2):
    packets = [packet for packet in plain if packet and packet[0] == 0x81]
    evidence = dict(source='device_info', status='absent', version=None,
                    response_count=len(packets), response_sizes=[len(p) for p in packets])
    if not packets:
        return evidence
    if reserved_bytes not in (2, 3):
        raise ProbeStop('UNVERIFIED_DEVICE_INFO_LAYOUT')
    if any(len(p) != 16 or p[7:7+reserved_bytes] != bytes(reserved_bytes) for p in packets):
        evidence['status'] = 'invalid_layout'
        return evidence
    version_start = 7 + reserved_bytes
    versions = sorted({f'0.{p[version_start]}.{p[version_start+1]}' for p in packets})
    if len(versions) != 1:
        evidence.update(status='conflict', reported_versions=versions)
        return evidence
    evidence['version'] = versions[0]
    evidence['status'] = 'supported' if versions[0] == '0.2.5' else 'unsupported'
    return evidence


def resolve_firmware(evidence):
    versions = {e['version'] for e in evidence if e['version'] is not None}
    if len(versions) > 1 or any(e['status'] == 'conflict' for e in evidence):
        raise ProbeStop('CONFLICTING_FIRMWARE_EVIDENCE')
    if any(e['status'] not in ('absent', 'supported', 'unsupported') for e in evidence):
        raise ProbeStop('INVALID_FIRMWARE_EVIDENCE')
    if not versions:
        raise ProbeStop('UNVERIFIED_FIRMWARE')
    if versions != {'0.2.5'}:
        raise ProbeStop('UNSUPPORTED_FIRMWARE')
    return '0.2.5'


def known_firmware(plain):
    # Existing device-info layout: do not expose its identity fields. Only the
    # documented target encoding is recognized; other versions remain unknown.
    for packet in plain:
        if (len(packet) == 16 and packet[0] == 0x81
                and packet[7:9] == b'\0\0' and packet[9:11] == b'\x02\x05'):
            return '0.2.5'
    return None


@dataclass(frozen=True)
class Snapshot:
    firmware: str
    storage_count: int
    records: tuple = field(repr=False)
    recording_state_verified: bool = False

    def __post_init__(self):
        normalized = []
        for row in self.records:
            copy = dict(row)
            try:
                copy['time'] = normalize_recording_time(copy['time'])
            except ValidationError:
                raise ProbeStop('UNVERIFIED_RECORDING_TIME') from None
            normalized.append(MappingProxyType(copy))
        object.__setattr__(self, 'records', tuple(normalized))
        if (self.firmware != '0.2.5' or type(self.storage_count) is not int
                or self.storage_count < 0 or len(self.records) != self.storage_count):
            raise ProbeStop('SNAPSHOT_NOT_INDEPENDENTLY_VERIFIED')
        names = set()
        indexes = set()
        for row in self.records:
            validate_name(row['name'])
            if row['name'] in names or row['index'] in indexes:
                raise ProbeStop('DUPLICATE_SNAPSHOT_IDENTITY')
            names.add(row['name'])
            indexes.add(row['index'])
            if type(row['size']) is not int or row['size'] <= 0:
                raise ProbeStop('INVALID_RECORDING_SIZE')
            stamp = row['time']
            try:
                if not re.fullmatch(r'[0-9]{14}', stamp):
                    raise ValueError()
                datetime.strptime(stamp, '%Y%m%d%H%M%S')
            except (TypeError, ValueError):
                raise ProbeStop('UNVERIFIED_RECORDING_TIME') from None

    def candidates(self):
        return sorted(self.records, key=lambda r: (r['size'], r['time'], r['name']))

    def public(self):
        return dict(firmware=self.firmware, storage_count=self.storage_count,
                    list_count=len(self.records), complete_by_storage_count=True,
                    recording_state_verified=self.recording_state_verified,
                    samples=[dict(sample=f'S{i:03d}', recorded_at=datetime.strptime(r['time'], '%Y%m%d%H%M%S').isoformat(),
                                  bytes=r['size'])
                             for i, r in enumerate(self.candidates(), 1)],
                    timestamp_basis='device time; not synchronized or independently verified',
                    ordering='size ascending; duration not inferred')


def assert_comparable(before, after):
    # Raw names stay in memory; comparisons and errors reveal no names.
    def identities(snapshot):
        return {(r['name'], r['time'], r['size']) for r in snapshot.records}
    if (before.firmware != after.firmware
            or before.recording_state_verified != after.recording_state_verified
            or before.storage_count != after.storage_count
            or identities(before) != identities(after)):
        raise ProbeStop('RETENTION_OR_LIST_CHANGED_STOP')


@dataclass(frozen=True)
class ListingObservation:
    firmware: str
    storage_count: int
    records: tuple = field(repr=False)
    recording_state_verified: bool = field(default=False, init=False)
    storage_response_sizes: tuple = field(default=(), repr=False)
    list_response_sizes: tuple = field(default=(), repr=False)
    response_index_groups: tuple = field(default=(), repr=False)

    def __post_init__(self):
        if type(self.storage_count) is not int or not 0 <= self.storage_count <= 100000:
            raise ProbeStop('UNVERIFIED_STORAGE_COUNT')
        # Validate record shape/calendar/uniqueness separately from completeness.
        # This local validator count is never used as the device's expected count.
        checked = Snapshot(self.firmware, len(self.records), self.records)
        object.__setattr__(self, 'records', checked.records)

    def candidates(self):
        return Snapshot.candidates(self)

    def public(self):
        result = Snapshot.public(self)
        match = len(self.records) == self.storage_count
        result.update(observation_only=True, storage_trailer='unknown',
                      complete_by_storage_count=match, download_authorized=False,
                      responses=dict(storage=dict(count=len(self.storage_response_sizes), sizes=sorted(set(self.storage_response_sizes))),
                                     list=dict(count=len(self.list_response_sizes), sizes=sorted(set(self.list_response_sizes)))),
                      coverage=dict(independent_device_count=self.storage_count,
                                    strictly_parsed_unique=len(self.records),
                                    count_matches=match,
                                    conclusion='count_matched' if match else 'partial_or_inconsistent_not_complete'))
        return result


class ReadOnlyCard(Card):
    def __init__(self, *, progress=None):
        super().__init__(verbose=False, dump=False, do_auth=True)
        self.progress = progress or (lambda stage: None)
        self.firmware = None
        self.firmware_evidence = []
        self.firmware_structure = None
        self.response_sizes = {'authentication': [], 'storage': [], 'list': []}
        self._storage = []
        self._storage_started = False
        self.device_error_seen = False

    def log(self, *args):
        pass

    async def send(self, cmd, body=b''):
        if cmd not in READ_ONLY_COMMANDS:
            raise ProbeStop('NON_READ_ONLY_COMMAND_BLOCKED')
        if not self.authed:
            raise ProbeStop('NORMAL_AUTHENTICATION_REQUIRED')
        if self.device_error_seen:
            raise ProbeStop('DEVICE_ERROR_STOP')
        if cmd == C_LIST and (len(body) != 8 or struct.unpack('<II', body) not in LIST_REQUESTS):
            raise ProbeStop('BOUNDED_LIST_REQUEST_REQUIRED')
        if cmd == C_LIST and struct.unpack('<II', body) != (1, 5):
            counts = {row[0] for row in self._storage}
            if len(counts) != 1 or not 0 < next(iter(counts)) <= LIST_MAX_COUNT:
                raise ProbeStop('STABLE_BOUNDED_DEVICE_COUNT_REQUIRED')
            if struct.unpack('<II', body)[1] > next(iter(counts)):
                raise ProbeStop('LIST_WINDOW_EXCEEDS_DEVICE_COUNT')
        await super().send(cmd, body)

    async def download(self, *args, **kwargs):
        raise ProbeStop('LIVE_DOWNLOAD_DISABLED_THIS_ROUND')

    async def _send_logical(self, packet):
        if len(packet) != 16 or packet[0] not in (0x01, 0x02, 0x42, 0x43):
            raise ProbeStop('UNEXPECTED_AUTH_OPERATION_BLOCKED')
        await super()._send_logical(packet)

    async def connect_device(self, device, key, *, client_factory=None, manufacturer_data=None):
        # Use precisely the sole discovery result; do not rescan/select another.
        if client_factory is None:
            from bleak import BleakClient
            client_factory = BleakClient
        self.auth_key = bytes.fromhex(key)
        self.device = device
        self.client = client_factory(device, timeout=15.0)
        self.firmware_evidence = [advertisement_firmware(manufacturer_data)]
        try:
            await self.client.connect()
            self.progress('SUBSCRIBING_CONTROL')
            await self.client.start_notify(CH_NOTIFY, self._on_notify)
            self.progress('SUBSCRIBING_AUTH')
            await self.client.start_notify(CH_DAT_N, self._on_data)
            self.progress('AUTHENTICATING')
            if not await self.authenticate():
                raise ProbeStop('NORMAL_AUTHENTICATION_FAILED')
            replies = [p for p in self.data_plain if p and p[0] == 0xC3]
            if (not replies or len(replies[-1]) != 16
                    or replies[-1][:4] != b'\xc3\x01\x00\x01'):
                raise ProbeStop('AUTHENTICATION_CONFIRMATION_INVALID')
            self.progress('READING_FIRMWARE')
            self.firmware_structure = firmware_structure(manufacturer_data, self.data_plain)
            advertisement = self.firmware_evidence[0]
            extended = advertisement['response_sizes'] == [11]
            if extended and not self.firmware_structure['extended_layout_verified']:
                packets = [p for p in self.data_plain if p and p[0] == 0x81]
                self.firmware_evidence.append(dict(source='device_info', status='unverified_layout',
                    version=None, response_count=len(packets), response_sizes=[len(p) for p in packets]))
                raise ProbeStop('UNVERIFIED_11_BYTE_ADVERTISEMENT_LAYOUT')
            if extended:
                advertisement['status'] = 'supported'
            self.firmware_evidence.append(device_info_firmware(self.data_plain, reserved_bytes=3 if extended else 2))
            gatt_evidence = dict(source='gatt', status='absent', version=None,
                                 response_count=0, response_sizes=[])
            self.firmware_evidence.append(gatt_evidence)
            if self.client.services.get_characteristic(FIRMWARE_CHAR) is not None:
                value = bytes(await self.client.read_gatt_char(FIRMWARE_CHAR))
                gatt_evidence.update(response_count=1, response_sizes=[len(value)])
                try:
                    reported = value.decode('ascii').strip('\0 ')
                except UnicodeError:
                    gatt_evidence['status'] = 'invalid_layout'
                    raise ProbeStop('INVALID_FIRMWARE_EVIDENCE') from None
                if not re.fullmatch(r'0\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})', reported):
                    gatt_evidence['status'] = 'invalid_layout'
                    raise ProbeStop('INVALID_FIRMWARE_EVIDENCE')
                gatt_evidence.update(version=reported, status='supported' if reported == '0.2.5' else 'unsupported')
            self.firmware = resolve_firmware(self.firmware_evidence)
            self._check_protocol()
            if self.firmware != '0.2.5':
                raise ProbeStop('UNVERIFIED_FIRMWARE')
            return self
        except BaseException:
            await self.close()
            raise
        finally:
            self.auth_key = None
            self.data_plain.clear()
            self.data_resp.clear()

    def public_diagnostics(self):
        return dict(firmware=self.firmware, firmware_evidence=self.firmware_evidence,
                    firmware_structure=self.firmware_structure,
                    list_response_index_groups=[list(group) for group in getattr(self, '_list_index_groups', ())],
                    storage_observation=dict(independent_counts=sorted({r[0] for r in self._storage}),
                                             trailer='unknown', recording_state_verified=False),
                    responses={source: dict(count=len(sizes), sizes=sorted(set(sizes)))
                               for source, sizes in self.response_sizes.items()})

    def _on_data(self, channel, data):
        self.response_sizes['authentication'].append(len(data))
        super()._on_data(channel, data)

    def _on_notify(self, _, data):
        # No raw notification history, frame log or exception payload recording.
        self._rx.extend(data)
        try:
            for cmd, body in iter_frames(self._rx):
                self._dispatch(cmd, body)
        except (ValidationError, UnicodeError, ProbeStop):
            self.protocol_error = 'CONTROL_FRAME_VALIDATION_FAILED'

    def _dispatch(self, cmd, body):
        if cmd == 0x0545:
            self.device_error_seen = True
        if cmd in (C_STORAGE, C_LIST):
            self.response_sizes['storage' if cmd == C_STORAGE else 'list'].append(len(body))
        if cmd == C_LIST and (len(self.response_sizes['list']) > 16 or sum(self.response_sizes['list']) > 32768):
            raise ProbeStop('LIST_RESPONSE_LIMIT_EXCEEDED')
        if cmd == C_STORAGE:
            if len(body) != 12:
                raise ProbeStop('INVALID_STORAGE_RESPONSE')
            count, free_kb, status = struct.unpack('<III', body)
            if count > 100000:
                raise ProbeStop('UNVERIFIED_STORAGE_COUNT')
            self._storage.append((count, free_kb, status))
        super()._dispatch(cmd, body)

    async def storage_count(self, *, timeout=2.0, observation_only=False):
        if self._storage_started:
            raise ProbeStop('FRESH_STORAGE_SESSION_REQUIRED')
        self._storage_started = True
        self._storage.clear()
        self._check_protocol()
        await self.send(C_STORAGE)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self._check_protocol()
            if self.err is not None:
                raise ProbeStop('DEVICE_REPORTED_ERROR')
            await asyncio.sleep(0.01)
        self._check_protocol()
        if self._rx:
            raise ProbeStop('TRUNCATED_STORAGE_RESPONSE')
        if not self._storage:
            raise ProbeStop('INDEPENDENT_STORAGE_COUNT_UNAVAILABLE')
        if observation_only:
            if len({record[0] for record in self._storage}) != 1:
                raise ProbeStop('STORAGE_COUNT_CHANGED_STOP')
            return self._storage[0][0]
        if len(set(self._storage)) != 1:
            raise ProbeStop('STORAGE_STATE_CHANGED_STOP')
        # The trailing field's meaning is not verified. Require a conservative
        # zero trailer for this read-only probe; do not call it an idle flag.
        if self._storage[0][2] != 0:
            raise ProbeStop('UNVERIFIED_STORAGE_TRAILER_STOP')
        return self._storage[0][0]

    async def snapshot(self, *, timeout=5.0, storage_timeout=2.0, list_request=(1, 5)):
        self.progress('READING_STORAGE')
        count = await self.storage_count(timeout=storage_timeout, observation_only=True)
        self.progress('READING_LIST')
        rows = await self.observe_list(timeout=timeout, list_request=list_request)
        if {record[0] for record in self._storage} != {count}:
            raise ProbeStop('STORAGE_COUNT_CHANGED_STOP')
        return ListingObservation(self.firmware, count, tuple(rows),
                                  storage_response_sizes=tuple(self.response_sizes['storage']),
                                  list_response_sizes=tuple(self.response_sizes['list']),
                                  response_index_groups=tuple(self._list_index_groups))

    async def observe_list(self, *, timeout=5.0, list_request=(1, 5)):
        # This is deliberately separate from Card.get_list's strict completeness
        # gate. Partial observations never become a download-ready Snapshot.
        self._check_protocol()
        if list_request not in LIST_REQUESTS:
            raise ProbeStop('BOUNDED_LIST_REQUEST_REQUIRED')
        if list_request != (1, 5) and self._storage and list_request[1] > self._storage[0][0]:
            raise ProbeStop('LIST_WINDOW_EXCEEDS_DEVICE_COUNT')
        if self._list_started:
            raise ProbeStop('FRESH_LIST_SESSION_REQUIRED')
        self._list_started = True
        self.list_responses = []
        self.err = None
        await self.send(C_STATUS)
        await self.send(C_LIST, struct.pack('<II', *list_request))
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self._check_protocol()
            if self.err is not None:
                raise ProbeStop('DEVICE_REPORTED_LIST_ERROR')
            await asyncio.sleep(0.01)
        self._check_protocol()
        if self.err is not None:
            raise ProbeStop('DEVICE_REPORTED_LIST_ERROR')
        if self._rx:
            raise ProbeStop('TRUNCATED_LIST_RESPONSE')
        if not self.list_responses:
            raise ProbeStop('LIST_RESPONSE_UNAVAILABLE')
        # Indexes are scoped to one response, not stable recording identities.
        # Keep strict parsing within each response, then compare names+metadata.
        records = {}
        self._list_index_groups = []
        for response in self.list_responses:
            parsed = parse_list(response)
            indexes = []
            for row in parsed:
                if not re.fullmatch(r'[0-9]{1,10}', row['index']) or int(row['index']) > 0xffffffff:
                    raise ValidationError('Unverified numeric list index')
                indexes.append(int(row['index']))
                old = records.get(row['name'])
                if old is not None and (old['time'], old['size']) != (row['time'], row['size']):
                    raise ValidationError('Conflicting list record')
                records[row['name']] = dict(row)
            self._list_index_groups.append(tuple(indexes))
        return [dict(row, index=str(i)) for i, row in enumerate(records.values(), 1)]

    async def close(self):
        await super().close()
        self.auth_key = None
        self.data_resp.clear()
        self.data_plain.clear()
        self.device = None


async def inspect_live(*, progress=None, scanner=None, client_factory=None,
                       credential_provider=None, card_factory=ReadOnlyCard):
    progress = progress or (lambda stage: None)
    progress('SCANNING')
    candidate = await discover_unique(scanner=scanner)
    progress('UNIQUE_CANDIDATE_DISCOVERED')
    provider = credential_provider or (lambda: owner_credential(use_owner_client=True))
    progress('LOADING_OWNER_CONFIG')
    key = provider()
    @asynccontextmanager
    async def session():
        card = card_factory(progress=progress)
        try:
            progress('CONNECTING')
            await card.connect_device(candidate.device, key, client_factory=client_factory,
                                      manufacturer_data=candidate.manufacturer_data)
            yield card
        except BaseException as exc:
            exc.p0_diagnostics = card.public_diagnostics()
            raise
        finally:
            await card.close()
    from p0_pages import collect_pages
    try:
        return await collect_pages(session, progress=progress)
    finally:
        key = None


class RetentionWorkflow:
    """A/B/C protocol-neutral orchestration, with an explicit download gate.

    The shipped live ReadOnlyCard cannot download even if this gate is passed.
    Offline tests supply synthetic cards using the corrected receiver.
    """
    def __init__(self, session_factory):
        self.session_factory = session_factory
        self.before = None

    async def read_before(self):
        async with self.session_factory() as card:
            self.before = await card.snapshot()
        return self.before.public()

    async def complete(self, sample, *, download_authorized=False):
        if not download_authorized:
            raise ProbeStop('TARGET_AND_DOWNLOAD_AUTHORIZATION_REQUIRED')
        if self.before is None:
            raise ProbeStop('VERIFIED_BEFORE_SNAPSHOT_REQUIRED')
        if not self.before.recording_state_verified:
            raise ProbeStop('RECORDING_STATE_UNVERIFIED_STOP')
        candidates = self.before.candidates()
        aliases = {f'S{i:03d}': row for i, row in enumerate(candidates, 1)}
        if sample not in aliases:
            raise ProbeStop('UNKNOWN_TARGET_ALIAS')
        target = aliases[sample]
        async with self.session_factory() as card:
            if card.firmware != self.before.firmware:
                raise ProbeStop('FIRMWARE_CHANGED_STOP')
            raw = await card.download(target['name'], expected_size=target['size'])
            if len(raw) != target['size']:
                raise ProbeStop('LOCAL_SIZE_MISMATCH')
            validate_ogg(raw)
            after = await card.snapshot()
            assert_comparable(self.before, after)
        async with self.session_factory() as card:
            reconnected = await card.snapshot()
            assert_comparable(self.before, reconnected)
        return dict(status='SYNTHETIC_OR_AUTHORIZED_RETENTION_MATCH', sample=sample,
                    bytes=len(raw), sha256=hashlib.sha256(raw).hexdigest(),
                    A=self.before.public(), B=after.public(), C=reconnected.public())


def write_public_result(path, payload):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix('.part')
    data = dict(schema='koe-p0-list-v1', audio_downloaded=False,
                time=datetime.now().astimezone().isoformat(), **payload)
    with open(temporary, 'w', encoding='utf-8') as stream:
        os.chmod(temporary, 0o600)
        json.dump(data, stream, ensure_ascii=True, indent=2)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)


def archive_public_result(path):
    path = Path(path)
    if not path.exists():
        return
    data = json.loads(path.read_text(encoding='utf-8'))
    terminal = ('LIST_OBSERVED', 'LIST_PARTIAL_COUNT_MISMATCH', 'LIST_PAGING_PARTIAL', 'LIST_READY_AWAIT_TARGET', 'BLOCKED')
    if data.get('schema') != 'koe-p0-list-v1' or data.get('status') not in terminal:
        return
    history = path.parent / 'history'
    if history.is_symlink():
        raise ProbeStop('RESULT_HISTORY_UNSAFE')
    history.mkdir(mode=0o700, exist_ok=True)
    if history.stat().st_uid != os.getuid() or history.stat().st_mode & 0o077:
        raise ProbeStop('RESULT_HISTORY_NOT_PRIVATE')
    # Future native atomic writes replace result.json, never this archived inode.
    os.link(path, history / ('list-result-' + uuid.uuid4().hex + '.json'))


def app_main(result_path):
    os.umask(0o077)
    last_stage = 'STARTED'
    def progress(stage):
        nonlocal last_stage
        last_stage = stage
        write_public_result(result_path, dict(status=stage))
    def preserve_partial(public):
        write_public_result(result_path, dict(status='LIST_PAGING_PARTIAL', **public))
        archive_public_result(result_path)
    progress.observation = preserve_partial
    try:
        archive_public_result(result_path)
        progress('STARTED')
        snapshot = asyncio.run(inspect_live(progress=progress))
        public = snapshot.public()
        if public.get('observation_only'):
            status = 'LIST_OBSERVED' if public['complete_by_storage_count'] else 'LIST_PARTIAL_COUNT_MISMATCH'
        else:
            status = 'LIST_READY_AWAIT_TARGET'
        write_public_result(result_path, dict(status=status, **public))
        archive_public_result(result_path)
        return 0
    except BaseException as exc:
        if isinstance(exc, ProbeStop):
            code = exc.code
        elif isinstance(exc, ValidationError):
            code = 'STRICT_RECEIVE_VALIDATION_FAILED'
        elif isinstance(exc, TimeoutError):
            code = 'READ_ONLY_RESPONSE_TIMEOUT'
        else:
            reason = getattr(getattr(exc, 'reason', None), 'name', None)
            # Only a known library enum is admitted, not arbitrary exception text.
            allowed = {'NO_BLUETOOTH', 'POWERED_OFF', 'DENIED_BY_USER', 'DENIED_BY_SYSTEM', 'UNKNOWN'}
            code = 'BLE_' + reason if reason in allowed else 'READ_ONLY_RUNTIME_BLOCKED'
        payload = dict(status='BLOCKED', failed_stage=last_stage, reason=code)
        diagnostics = getattr(exc, 'p0_diagnostics', None)
        if diagnostics is not None:
            payload['diagnostics'] = diagnostics
        write_public_result(result_path, payload)
        archive_public_result(result_path)
        return 3
