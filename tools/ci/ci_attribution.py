"""Frozen CI60 wire-v1 consumer. Private sidecars never enter the public report.

Functional outcome, observation quality and interpretation are independent.
No signature/authentication or cryptographic analysis is performed.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import stat

import realclock_observation as original

NAME = 'ci60-attribution-v1.json'
NONCE_KEY = 'KOE_CI60_ATTRIBUTION_NONCE'
LIMIT = 65536
LOG_LIMIT = 1048576
WINDOW_LIMIT = 32768
PUBLIC_LIMIT = 65536
COUNTER = 1000000
DURATION = 600000000
U64 = 2**64 - 1
LABELS = ('txn_before', 'txn_after', 'worker_queue', 'worker_admission', 'worker_work', 'worker_resume',
          'sampler_pulse', 'canary_submit', 'canary_body', 'recorder_sleep', 'recorder_other')
FLAGS = ('SNAPSHOT_UNAVAILABLE', 'ARM_UNAVAILABLE', 'IN_FLIGHT_AT_CUTOFF', 'LOCK_DROP', 'FULL_DROP',
         'CLOCK_FAILURE', 'COUNTER_OVERFLOW', 'OMITTED', 'OPEN_AT_CUTOFF', 'UNSTARTED_RESERVATION', 'ORDER_UNAVAILABLE')
COUNT_FIELDS = ('requested', 'stored', 'finished', 'lockDropped', 'fullDropped', 'finishDropped', 'afterFreeze',
                'clockFailures', 'activeAtCutoff', 'omitted', 'openAtCutoff', 'unstartedReservations', 'selectedRecords', 'counterOverflow')
AGG_FIELDS = ('label', 'requests', 'begins', 'finishes', 'lost', 'intersecting', 'selected', 'omitted', 'openAtCutoff')
REASONS = ('NONE', 'PARTIAL_CAPTURE', 'MISSING', 'UNSAFE_FILE', 'INVALID_WIRE', 'BINDING_MISMATCH',
           'UNSUPPORTED_CLOCK', 'ORDER', 'OVERFLOW', 'CAPTURE_UNAVAILABLE')
OUTCOMES = ('passed', 'watchdog', 'otherError')
KINDS = ('sync', 'envelope', 'point', 'recorder')
SCOPE = 'original_realClock_window_selected_labels'
COVERAGE = 'earlier_work_unknown'
MEANING = 'sum_of_probe_wall_bounds_not_cpu_occupancy'
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC


class Invalid(ValueError):
    def __init__(self, reason='INVALID_WIRE'):
        self.reason = reason if reason in REASONS else 'INVALID_WIRE'
        super().__init__()  # no raw values or paths in an exception


def keys(value, fields):
    if type(value) is not dict or set(value) != set(fields):
        raise Invalid()


def number(value, maximum=U64, minimum=0, nullable=False):
    if nullable and value is None:
        return value
    if type(value) is not int or not minimum <= value <= maximum:
        raise Invalid()
    return value


def boolean(value):
    if type(value) is not bool:
        raise Invalid()


def choice(value, values):
    if type(value) is not str or value not in values:
        raise Invalid()


def hexadecimal(value, width):
    if type(value) is not str or re.fullmatch('[0-9a-f]{' + str(width) + '}', value) is None:
        raise Invalid('BINDING_MISMATCH')


def decode(data):
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                raise Invalid()
            result[key] = value
        return result
    def constant(_):
        raise Invalid()
    if type(data) is not bytes or not 1 <= len(data) <= LIMIT:
        raise Invalid()
    try:
        return json.loads(data.decode('utf-8', errors='strict'), object_pairs_hook=pairs, parse_constant=constant)
    except (ValueError, UnicodeError, RecursionError):
        raise Invalid() from None


def window_bytes(raw, envelope):
    """Return the actual original encoded Data bytes, never a reserialized dict."""
    try:
        original.validate_envelope(envelope)
        if envelope['status'] != 'available' or type(raw) is not bytes or len(raw) > LOG_LIMIT:
            raise Invalid('BINDING_MISMATCH')
        marker = b'KOE_REALCLOCK_WINDOW'
        if raw.count(marker) != 1:
            raise Invalid('BINDING_MISMATCH')
        prefix = b'\nKOE_REALCLOCK_WINDOW '
        start = raw.find(prefix)
        if start < 0:
            raise Invalid('BINDING_MISMATCH')
        start += len(prefix)
        end = raw.find(b'\n', start)
        if end < 0 or end - start > WINDOW_LIMIT:
            raise Invalid('BINDING_MISMATCH')
        body = raw[start:end]
        parsed = original.decode(body, WINDOW_LIMIT)
        original.validate_window(parsed)
        if parsed != envelope['window']:
            raise Invalid('BINDING_MISMATCH')
        return body, parsed['outcome']
    except (original.Invalid, KeyError, TypeError, ValueError, RecursionError):
        raise Invalid('BINDING_MISMATCH') from None


def original_outcome(envelope):
    try:
        original.validate_envelope(envelope)
        return envelope['window']['outcome'] if envelope['status'] == 'available' else None
    except (original.Invalid, KeyError, TypeError, ValueError, RecursionError):
        return None


def unavailable(reason='MISSING', outcome=None):
    if outcome not in OUTCOMES:
        outcome = None
    return dict(schema=1, status='unavailable', reason=reason if reason in REASONS and reason not in ('NONE','PARTIAL_CAPTURE') else 'INVALID_WIRE',
                scope=SCOPE, initialCoverage=COVERAGE, outcome=outcome, cause='UNKNOWN',
                interpretation='NOT_REPRODUCED' if outcome == 'passed' else 'INCOMPLETE' if outcome else 'UNAVAILABLE',
                window=None, counters=None, observer=None, aggregates=[], records=[])


def _counts(value, public=False):
    keys(value, COUNT_FIELDS)
    for name in COUNT_FIELDS:
        if name == 'counterOverflow':
            boolean(value[name])
        elif name == 'selectedRecords':
            number(value[name], 64)
        elif name in ('stored', 'omitted', 'openAtCutoff', 'unstartedReservations'):
            number(value[name], 2048, nullable=True)
        else:
            number(value[name], COUNTER if public else U64)


def _aggregates(rows, public=False):
    if type(rows) is not list or len(rows) != len(LABELS):
        raise Invalid()
    for row, label in zip(rows, LABELS):
        keys(row, AGG_FIELDS)
        if row['label'] != label:
            raise Invalid()
        for name in ('requests', 'begins', 'finishes', 'lost'):
            number(row[name], COUNTER if public else U64)
        number(row['selected'], 64)
        for name in ('intersecting', 'omitted', 'openAtCutoff'):
            number(row[name], 2048, nullable=True)


def _frozen_counts(counts, aggregates, records):
    # ONLY deterministic facts from frozen slots, not equalities between atomic
    # requested/finished/observer/per-label loads (not a multi-counter transaction).
    if counts['selectedRecords'] != len(records):
        raise Invalid()
    missing = counts['stored'] is None
    for name in ('omitted', 'openAtCutoff', 'unstartedReservations'):
        if (counts[name] is None) != missing:
            raise Invalid()
    if missing and records:
        raise Invalid()
    for row in aggregates:
        label = row['label']
        selected = [r for r in records if r['label'] == label]
        if row['selected'] != len(selected):
            raise Invalid()
        if any((row[name] is None) != missing for name in ('intersecting', 'omitted', 'openAtCutoff')):
            raise Invalid()
        if not missing:
            if (row['intersecting'] - row['selected'] != row['omitted'] or
                    not sum(r['rightCensored'] for r in selected) <= row['openAtCutoff'] <= row['intersecting']):
                raise Invalid()
    if not missing:
        if (counts['omitted'] != sum(row['omitted'] for row in aggregates) or
                counts['openAtCutoff'] != sum(row['openAtCutoff'] for row in aggregates) or
                counts['selectedRecords'] + counts['omitted'] + counts['unstartedReservations'] > counts['stored']):
            raise Invalid()


def validate_private(value):
    keys(value, ('schema', 'nonce', 'writerPID', 'writerSessionID', 'windowSha256', 'outcome', 'clock', 'timebase',
                 'window', 'initialization', 'counts', 'observer', 'capture', 'flags', 'aggregates', 'records'))
    number(value['schema'], 1, 1)
    hexadecimal(value['nonce'], 32); hexadecimal(value['windowSha256'], 64)
    number(value['writerPID'], 2147483647, 1); number(value['writerSessionID'], 2147483647, 1)
    choice(value['outcome'], OUTCOMES)
    if value['clock'] != 'mach_continuous_time':
        raise Invalid('UNSUPPORTED_CLOCK')
    keys(value['timebase'], ('numer', 'denom'))
    for item in value['timebase'].values():
        if type(item) is not int:
            raise Invalid()
        if not 1 <= item <= 4294967295:
            raise Invalid('UNSUPPORTED_CLOCK')
    keys(value['window'], ('armLo', 'armHi', 'cutoff'))
    lo, hi, cutoff = (value['window'][name] for name in ('armLo', 'armHi', 'cutoff'))
    number(lo, U64, 1, nullable=True); number(hi, U64, 1, nullable=True); number(cutoff, U64, 1)
    keys(value['initialization'], ('gateBegin', 'gateReady', 'begin', 'ready', 'coverage'))
    init = value['initialization']
    for name in ('gateBegin', 'gateReady', 'begin', 'ready'):
        number(init[name], U64, 1)
    if init['coverage'] != 'first_selected_call_earlier_work_unknown':
        raise Invalid()
    _counts(value['counts']); _aggregates(value['aggregates'])
    keys(value['observer'], ('calls', 'totalTicks', 'meaning'))
    number(value['observer']['calls']); number(value['observer']['totalTicks'])
    if value['observer']['meaning'] != MEANING:
        raise Invalid()
    choice(value['capture'], ('available', 'partial', 'unavailable'))
    flags = value['flags']
    if type(flags) is not list or len(flags) > 11 or any(type(flag) is not str or flag not in FLAGS for flag in flags) or len(set(flags)) != len(flags):
        raise Invalid()
    records = value['records']
    if type(records) is not list or len(records) > 64:
        raise Invalid()
    for row in records:
        keys(row, ('label', 'kind', 'begin', 'end', 'acquired', 'stamp', 'rightCensored'))
        choice(row['label'], LABELS); choice(row['kind'], KINDS)
        number(row['begin'], U64, 1)
        for name in ('end', 'acquired', 'stamp'):
            number(row[name], U64, 1, nullable=True)
        boolean(row['rightCensored'])
        bound = cutoff if row['end'] is None else row['end']
        if not row['begin'] <= bound <= cutoff or row['rightCensored'] != (row['end'] is None):
            raise Invalid('ORDER')
        if lo is not None and bound < lo:
            raise Invalid('ORDER')
        if row['acquired'] is not None and not row['begin'] <= row['acquired'] <= bound:
            raise Invalid('ORDER')
        if row['stamp'] is not None and (row['acquired'] is None or not row['acquired'] <= row['stamp'] <= bound):
            raise Invalid('ORDER')
        if row['kind'] == 'point' and row['end'] != row['begin']:
            raise Invalid('ORDER')
    _frozen_counts(value['counts'], value['aggregates'], records)
    counts = value['counts']; expected = set()
    if counts['stored'] is None: expected.add('SNAPSHOT_UNAVAILABLE')
    if lo is None or hi is None: expected.add('ARM_UNAVAILABLE')
    if counts['activeAtCutoff'] > 0: expected.add('IN_FLIGHT_AT_CUTOFF')
    if counts['lockDropped'] > 0 or counts['finishDropped'] > 0: expected.add('LOCK_DROP')
    if counts['fullDropped'] > 0: expected.add('FULL_DROP')
    if counts['clockFailures'] > 0: expected.add('CLOCK_FAILURE')
    if counts['counterOverflow']: expected.add('COUNTER_OVERFLOW')
    if counts['omitted'] is not None and counts['omitted'] > 0: expected.add('OMITTED')
    if counts['openAtCutoff'] is not None and counts['openAtCutoff'] > 0: expected.add('OPEN_AT_CUTOFF')
    if counts['unstartedReservations'] is not None and counts['unstartedReservations'] > 0: expected.add('UNSTARTED_RESERVATION')
    order = (lo is not None and hi is not None and counts['stored'] is not None and
             init['gateBegin'] <= init['gateReady'] <= init['begin'] <= init['ready'] <= lo <= hi <= cutoff)
    if not order: expected.add('ORDER_UNAVAILABLE')
    unusable = bool(expected & {'SNAPSHOT_UNAVAILABLE', 'ARM_UNAVAILABLE', 'ORDER_UNAVAILABLE', 'CLOCK_FAILURE', 'COUNTER_OVERFLOW'})
    capture = 'unavailable' if unusable else 'partial' if expected else 'available'
    if set(flags) != expected or value['capture'] != capture:
        raise Invalid()
    return value


def _us(ticks, timebase):
    converted = ticks * timebase['numer'] // (timebase['denom'] * 1000)
    if not 0 <= converted <= DURATION:
        raise Invalid('OVERFLOW')
    return converted


def _interpret(outcome, status, records):
    if outcome == 'passed': return 'NOT_REPRODUCED'
    if outcome not in OUTCOMES: return 'UNAVAILABLE'
    if status != 'available': return 'INCOMPLETE'
    return 'SELECTED_OVERLAP' if any(r['kind'] == 'sync' or r['label'] == 'worker_work' for r in records) else 'UNEXPLAINED_UNOBSERVED_PATH'


def project(value, outcome):
    validate_private(value)
    if value['outcome'] != outcome:
        raise Invalid('BINDING_MISMATCH')
    if value['capture'] == 'unavailable':
        reason = ('OVERFLOW' if value['counts']['counterOverflow'] else
                  'CAPTURE_UNAVAILABLE' if value['window']['armLo'] is None or value['window']['armHi'] is None or value['counts']['stored'] is None else
                  'ORDER' if 'ORDER_UNAVAILABLE' in value['flags'] else 'CAPTURE_UNAVAILABLE')
        return unavailable(reason, outcome)
    if (any(value['counts'][key] > COUNTER for key in COUNT_FIELDS if key not in
            ('stored','omitted','openAtCutoff','unstartedReservations','selectedRecords','counterOverflow'))
            or value['observer']['calls'] > COUNTER
            or any(row[key] > COUNTER for row in value['aggregates'] for key in ('requests','begins','finishes','lost'))):
        raise Invalid('OVERFLOW')
    lo, hi, end = (value['window'][key] for key in ('armLo', 'armHi', 'cutoff'))
    tb = value['timebase']; duration = _us(end - lo, tb)
    records = []
    for row in value['records']:
        def relative(tick): return None if tick is None else _us(max(0, tick - lo), tb)
        records.append(dict(label=row['label'], kind=row['kind'], beginUs=relative(row['begin']), endUs=relative(row['end']),
                            observedThroughUs=duration if row['end'] is None else relative(row['end']), leftCensored=row['begin'] < lo,
                            rightCensored=row['rightCensored'], acquiredUs=relative(row['acquired']),
                            acquiredCensored=None if row['acquired'] is None else row['acquired'] < lo,
                            stampUs=relative(row['stamp']), stampCensored=None if row['stamp'] is None else row['stamp'] < lo))
    result = dict(schema=1, status=value['capture'], reason='NONE' if value['capture'] == 'available' else 'PARTIAL_CAPTURE',
                  scope=SCOPE, initialCoverage=COVERAGE, outcome=outcome, cause='UNKNOWN',
                  interpretation=_interpret(outcome, value['capture'], records),
                  window=dict(durationUs=duration, armUncertaintyUs=_us(hi - lo, tb)), counters=dict(value['counts']),
                  observer=dict(calls=value['observer']['calls'], totalUs=_us(value['observer']['totalTicks'], tb), meaning=MEANING),
                  aggregates=[dict(row) for row in value['aggregates']], records=records)
    validate_public(result)
    return result


def validate_public(value):
    keys(value, ('schema', 'status', 'reason', 'scope', 'initialCoverage', 'outcome', 'cause', 'interpretation',
                 'window', 'counters', 'observer', 'aggregates', 'records'))
    number(value['schema'], 1, 1); choice(value['status'], ('available', 'partial', 'unavailable')); choice(value['reason'], REASONS)
    if value['scope'] != SCOPE or value['initialCoverage'] != COVERAGE or value['cause'] != 'UNKNOWN': raise Invalid()
    if value['outcome'] is not None: choice(value['outcome'], OUTCOMES)
    choice(value['interpretation'], ('NOT_REPRODUCED', 'SELECTED_OVERLAP', 'UNEXPLAINED_UNOBSERVED_PATH', 'INCOMPLETE', 'UNAVAILABLE'))
    if value['status'] == 'unavailable':
        if (value['reason'] in ('NONE', 'PARTIAL_CAPTURE') or any(value[k] is not None for k in ('window','counters','observer')) or
                value['aggregates'] != [] or value['records'] != [] or value['interpretation'] != _interpret(value['outcome'], 'unavailable', [])):
            raise Invalid()
    else:
        if value['outcome'] is None or value['reason'] != ('NONE' if value['status'] == 'available' else 'PARTIAL_CAPTURE'): raise Invalid()
        keys(value['window'], ('durationUs', 'armUncertaintyUs'))
        duration = number(value['window']['durationUs'], DURATION)
        if number(value['window']['armUncertaintyUs'], DURATION) > duration: raise Invalid()
        _counts(value['counters'], public=True); _aggregates(value['aggregates'], public=True)
        counts = value['counters']
        if (any(counts[k] is None for k in ('stored','omitted','openAtCutoff','unstartedReservations')) or
                counts['clockFailures'] or counts['counterOverflow']): raise Invalid()
        partial = any(counts[k] for k in ('lockDropped','finishDropped','fullDropped','activeAtCutoff','omitted','openAtCutoff','unstartedReservations'))
        if partial != (value['status'] == 'partial'): raise Invalid()
        keys(value['observer'], ('calls','totalUs','meaning'))
        number(value['observer']['calls'], COUNTER); number(value['observer']['totalUs'], DURATION)
        if value['observer']['meaning'] != MEANING: raise Invalid()
        if type(value['records']) is not list or len(value['records']) > 64: raise Invalid()
        for row in value['records']:
            keys(row, ('label','kind','beginUs','endUs','observedThroughUs','leftCensored','rightCensored',
                       'acquiredUs','acquiredCensored','stampUs','stampCensored'))
            choice(row['label'], LABELS); choice(row['kind'], KINDS)
            for name in ('leftCensored','rightCensored'): boolean(row[name])
            number(row['beginUs'], duration); number(row['observedThroughUs'], duration)
            number(row['endUs'], duration, nullable=True)
            if (row['rightCensored'] != (row['endUs'] is None) or row['beginUs'] > row['observedThroughUs'] or
                    row['observedThroughUs'] != (duration if row['endUs'] is None else row['endUs']) or
                    row['leftCensored'] and row['beginUs'] != 0): raise Invalid()
            for name in ('acquired','stamp'):
                tick, censored = row[name+'Us'], row[name+'Censored']
                number(tick, duration, nullable=True)
                if tick is None:
                    if censored is not None: raise Invalid()
                else:
                    boolean(censored)
                    if not row['beginUs'] <= tick <= row['observedThroughUs'] or censored and tick != 0: raise Invalid()
            if row['stampUs'] is not None and (row['acquiredUs'] is None or row['stampUs'] < row['acquiredUs']): raise Invalid()
            if row['acquiredCensored'] is True and not row['leftCensored']: raise Invalid()
            if row['stampCensored'] is True and row['acquiredCensored'] is not True: raise Invalid()
            if row['kind'] == 'point' and row['endUs'] != row['beginUs']: raise Invalid()
        _frozen_counts(counts, value['aggregates'], value['records'])
        if value['interpretation'] != _interpret(value['outcome'], value['status'], value['records']): raise Invalid()
    if len(json.dumps(value, separators=(',', ':'), ensure_ascii=True).encode()) > PUBLIC_LIMIT:
        raise Invalid('OVERFLOW')
    return value


def _read_sidecar(directory):
    descriptors = []
    try:
        text = os.fspath(directory)
        if type(text) is not str or '\\' in text or '..' in Path(text).parts or any(ord(c) < 32 for c in text): raise Invalid('UNSAFE_FILE')
        path = Path(text)
        if not path.is_absolute(): raise Invalid('UNSAFE_FILE')
        fd = os.open('/', DIRECTORY); descriptors.append(fd)
        for part in path.parts[1:]:
            fd = os.open(part, DIRECTORY, dir_fd=fd); descriptors.append(fd)
        info = os.fstat(fd)
        if info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o700: raise Invalid('UNSAFE_FILE')
        with os.scandir(fd) as entries:
            for index, entry in enumerate(entries):
                if index >= 4096 or entry.name.startswith('ci60-attribution-v1') and entry.name != NAME: raise Invalid('UNSAFE_FILE')
        source = os.open(NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=fd); descriptors.append(source)
        before = os.fstat(source)
        def identity(s): return (s.st_dev,s.st_ino,s.st_mode,s.st_uid,s.st_nlink,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.geteuid() or before.st_nlink != 1 or
                stat.S_IMODE(before.st_mode) != 0o600 or not 1 <= before.st_size <= LIMIT): raise Invalid('UNSAFE_FILE')
        data = bytearray()
        while len(data) <= LIMIT:
            block = os.read(source, min(8192, LIMIT + 1 - len(data)))
            if not block: break
            data.extend(block)
        after = os.fstat(source); named = os.stat(NAME, dir_fd=fd, follow_symlinks=False)
        if len(data) > LIMIT or identity(before) != identity(after) or identity(after) != identity(named) or len(data) != after.st_size:
            raise Invalid('UNSAFE_FILE')
        return bytes(data)
    except FileNotFoundError:
        raise Invalid('MISSING') from None
    except (OSError, ValueError, TypeError):
        raise Invalid('UNSAFE_FILE') from None
    finally:
        for fd in reversed(descriptors): os.close(fd)


def read(directory, *, nonce, expected_session, raw_window_log, original_envelope, cleanup_complete):
    """Only the runner's fresh round context may call this after lifecycle cleanup.
    writerPID is intentionally NOT compared with the swift-driver PID/SID.
    """
    outcome = original_outcome(original_envelope)
    try:
        body, outcome = window_bytes(raw_window_log, original_envelope)
        if cleanup_complete is not True: raise Invalid('UNSAFE_FILE')
        try:
            hexadecimal(nonce, 32); number(expected_session, 2147483647, 1)
        except Invalid:
            raise Invalid('BINDING_MISMATCH') from None
        value = validate_private(decode(_read_sidecar(directory)))
        if (value['nonce'] != nonce or value['writerSessionID'] != expected_session or
                value['windowSha256'] != hashlib.sha256(body).hexdigest() or value['outcome'] != outcome):
            raise Invalid('BINDING_MISMATCH')
        return project(value, outcome)
    except Invalid as error:
        return unavailable(error.reason, outcome)
    except Exception:
        return unavailable('INVALID_WIRE', outcome)
