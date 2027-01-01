"""Closed, bounded projection of the original real-clock method's own window.

No inference about a queue failure, executor starvation or a clock defect. The
caller preserves the original process result; this module only checks evidence.
"""
import json
from contextlib import ExitStack
import stat
import os
from pathlib import Path
import re
import selectors
import signal
import time
import subprocess

PREFIX = b'KOE_REALCLOCK_WINDOW '
SAFE_PREFIX = 'KOE_REALCLOCK_SAFE '
METHOD = 'realClockFiresWithoutAnyManualAdvance'
SUITE = 'P1TimerDiagnosticTests'
FILE = 'apps/apple/KoeKit/Tests/KoeKitTests/P1TimerDiagnosticTests.swift'
MAX_RAW = 1024 * 1024
MAX_FRAME = 32768
MAX_EVENTS = 64
ATTO = 10**18
STAGES = {'sleepEntered', 'sleepReturned', 'sleepCancelled', 'clockRead',
          'endEntered', 'endReturned', 'waitStarted', 'waitPassed', 'waitFailed'}
REASONS = {'OK', 'MISSING', 'INVALID', 'TRUNCATED', 'BINDING', 'SOURCE', 'UNAVAILABLE'}


class Invalid(ValueError):
    pass


def exact(value, keys):
    if type(value) is not dict or set(value) != set(keys):
        raise Invalid()


def integer(value, low, high):
    if type(value) is not int or not low <= value <= high:
        raise Invalid()
    return value


def decode(raw, limit):
    if type(raw) is not bytes or len(raw) > limit:
        raise Invalid()
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise Invalid()
            result[key] = value
        return result
    def reject(_):
        raise Invalid()
    try:
        return json.loads(raw.decode('utf-8', errors='strict'), object_pairs_hook=unique, parse_constant=reject)
    except (ValueError, UnicodeError, RecursionError):
        raise Invalid() from None


def duration(value):
    exact(value, {'seconds', 'attoseconds'})
    seconds = integer(value['seconds'], 0, 3600)
    attoseconds = integer(value['attoseconds'], 0, ATTO - 1)
    return seconds * ATTO + attoseconds


def validate_window(value):
    exact(value, {'schema', 'suite', 'method', 'outcome', 'capacity', 'dropped', 'events'})
    integer(value['schema'], 1, 1)
    if value['suite'] != SUITE or value['method'] != METHOD or value['outcome'] not in ('passed', 'watchdog', 'otherError'):
        raise Invalid()
    integer(value['capacity'], MAX_EVENTS, MAX_EVENTS)
    integer(value['dropped'], 0, 0)  # Partial events never support an available projection.
    events = value['events']
    if type(events) is not list or not 2 <= len(events) <= MAX_EVENTS:
        raise Invalid()
    previous = -1
    counts = {name: 0 for name in STAGES}
    sleeps = {}
    for event in events:
        exact(event, {'stage', 'real', 'logical'})
        stage = event['stage']
        if type(stage) is not str or stage not in STAGES:
            raise Invalid()
        now = duration(event['real'])
        if now < previous:
            raise Invalid()
        previous = now
        counts[stage] += 1
        logical = event['logical']
        if stage in ('sleepEntered', 'sleepReturned', 'sleepCancelled', 'clockRead'):
            logical = duration(logical)
        elif logical is not None:
            raise Invalid()
        if stage == 'sleepEntered':
            if logical in sleeps:
                raise Invalid()  # This one-item/no-bytes method does not re-arm the same deadline.
            sleeps[logical] = 'sleeping'
        elif stage in ('sleepReturned', 'sleepCancelled'):
            if sleeps.get(logical) != 'sleeping':
                raise Invalid()
            sleeps[logical] = stage
        if stage == 'endReturned' and counts['endEntered'] != 1:
            raise Invalid()
    terminal = 'waitPassed' if value['outcome'] == 'passed' else 'waitFailed'
    if (counts['waitStarted'] != 1 or counts[terminal] != 1 or
            counts['waitFailed' if terminal == 'waitPassed' else 'waitPassed'] or
            events[-1]['stage'] != terminal or counts['endEntered'] > 1 or counts['endReturned'] > 1):
        raise Invalid()
    start = next(i for i, row in enumerate(events) if row['stage'] == 'waitStarted')
    if start >= len(events) - 1:
        raise Invalid()
    return value


def sha(value):
    if type(value) is not str or not re.fullmatch('[a-f0-9]{40}', value):
        raise Invalid()
    return value


def unavailable(head, source, reason='UNAVAILABLE'):
    return dict(schema=1, checkoutHead=head, sourceHead=source, status='unavailable',
                reason=reason, window=None)


def validate_envelope(value):
    exact(value, {'schema', 'checkoutHead', 'sourceHead', 'status', 'reason', 'window'})
    integer(value['schema'], 1, 1)
    for name in ('checkoutHead', 'sourceHead'):
        if value[name] is not None:
            sha(value[name])
    if type(value['reason']) is not str or value['reason'] not in REASONS:
        raise Invalid()
    if value['status'] == 'available':
        sha(value['checkoutHead']); sha(value['sourceHead'])
        if value['reason'] != 'OK':
            raise Invalid()
        validate_window(value['window'])
    elif value['status'] != 'unavailable' or value['reason'] == 'OK' or value['window'] is not None:
        raise Invalid()
    return value


def project(raw, head, source):
    # Never pass through a byte from an invalid record or an arbitrary exception.
    try:
        sha(head); sha(source)
    except Invalid:
        return unavailable(None, None, 'BINDING')
    if type(raw) is not bytes or len(raw) > MAX_RAW:
        return unavailable(head, source, 'TRUNCATED')
    found = []
    try:
        for line in raw.split(b'\n'):
            if b'KOE_REALCLOCK_WINDOW' not in line:
                continue
            if not line.startswith(PREFIX) or line.count(b'KOE_REALCLOCK_WINDOW') != 1:
                raise Invalid()
            found.append(validate_window(decode(line[len(PREFIX):], MAX_FRAME)))
            if len(found) > 1:
                raise Invalid()
        if not found:
            return unavailable(head, source, 'MISSING')
        return dict(schema=1, checkoutHead=head, sourceHead=source, status='available', reason='OK', window=found[0])
    except (Invalid, TypeError, KeyError, OverflowError):
        return unavailable(head, source, 'INVALID')


def checked_source(repo):
    # Same descriptor-relative/source-symbol boundary used by the existing consumer.
    from apple_check_diagnostics import ManagedRepo, SourceIndex, swift_code, DiagnosticFailure
    managed = None
    try:
        managed = ManagedRepo(repo)
        index = SourceIndex(managed)
        code = swift_code(managed.read(Path(FILE), 512 * 1024, 'SOURCE'))
        return (not index.limited and FILE in index.files and METHOD in index.swift_tests
                and len(re.findall(r'\bfunc\s+' + METHOD + r'\s*\(', code)) == 1
                and re.search(r'@Suite\s+struct\s+' + SUITE + r'\b', code) is not None
                and re.search(r'@Test\s+func\s+' + METHOD + r'\(\)\s+async\s+throws', code) is not None)
    except (DiagnosticFailure, OSError, TypeError, ValueError):
        return False
    finally:
        if managed is not None:
            managed.close()


def collect(repo, raw, head, source):
    # Evidence errors must not abort read_round before canonical/cleanup facts
    # are retained. An unavailable observation can never satisfy the v4 gate.
    try:
        sha(head); sha(source)
    except Invalid:
        return unavailable(None, None, 'BINDING')
    try:
        if not checked_source(repo):
            return unavailable(head, source, 'SOURCE')
        return project(raw, head, source)
    except Exception:
        return unavailable(head, source)


def read_snapshot(repo, summary, head, source):
    # Legacy synthetic/older trees lacking this method cannot carry its window.
    # No consumer import or source traversal is needed for that negative case.
    from shared_failure_summary import absolute_directory, path_parts
    try:
        with ExitStack() as stack:
            target = Path(repo) / FILE
            parent = absolute_directory(path_parts(target.parent), stack)
            fd = os.open(target.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
            stack.callback(os.close, fd)
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                return unavailable(head, source, 'SOURCE')
    except (OSError, ValueError):
        return unavailable(head, source, 'SOURCE')
    from apple_check_diagnostics import ManagedRepo
    managed = ManagedRepo(repo)
    try:
        document = decode(managed.read_bytes(managed.evidence_path(summary, 'SUMMARY'), 65536, 'SUMMARY'), 65536)
        if document.get('environment', {}).get('head') != head:
            raise Invalid()
        rows = document.get('checks')
        if type(rows) is not list or len(rows) != 1 or rows[0].get('name') != 'koekit-tests' or rows[0].get('status') != 'failed':
            raise Invalid()
        path = managed.evidence_path(rows[0].get('evidence'), 'LOG')
        raw = managed.read_bytes(path, MAX_RAW, 'LOG')
        if not checked_source(repo):
            return unavailable(head, source, 'SOURCE')
        return project(raw, head, source)
    finally:
        managed.close()


# Local object inspection only. Header and metadata limits are independent of
# message size. No author, signature, message or stderr reaches the projection.
_COMMIT_HEADER_LIMIT = 64 * 1024
_COMMIT_META_LIMIT = 128
_COMMIT_TIMEOUT = 10
_COMMIT_REAP_TIMEOUT = 2


def _parse_commit_header(header):
    if (type(header) is not bytes or len(header) > _COMMIT_HEADER_LIMIT
            or not header.endswith(b'\n\n') or b'\0' in header):
        raise Invalid()
    lines = header[:-2].split(b'\n')
    if not lines or re.fullmatch(rb'tree [a-f0-9]{40}', lines[0]) is None:
        raise Invalid()
    parents = []
    metadata = False
    previous = b'tree'
    identities = set()
    for line in lines[1:]:
        if line.startswith(b' '):
            # Folded signature/mergetag data is opaque, even if it says parent.
            if previous in (b'tree', b'parent'):
                raise Invalid()
            continue
        key, separator, value = line.partition(b' ')
        if not separator or re.fullmatch(rb'[a-z][a-z0-9-]{0,63}', key) is None:
            raise Invalid()
        if key == b'parent':
            if metadata or re.fullmatch(rb'[a-f0-9]{40}', value) is None:
                raise Invalid()
            parents.append(value.decode('ascii'))
            if len(parents) > 2:
                raise Invalid()
        else:
            metadata = True
            if key == b'tree':
                raise Invalid()
            if key in (b'author', b'committer'):
                if key in identities or not value:
                    raise Invalid()
                identities.add(key)
        previous = key
    if len(parents) != 2 or len(set(parents)) != 2 or identities != {b'author', b'committer'}:
        raise Invalid()
    return parents


def _commit_parents(repo, head):
    """Read exactly the requested original commit's raw header. --batch exposes
    object ID/type/size without tag peeling; --no-replace-objects bypasses replace
    refs. It does not traverse parents, so a depth-1 object works identically.
    """
    sha(head)
    process = None
    try:
        process = subprocess.Popen(['git', '--no-replace-objects', '--no-optional-locks', '-C', str(repo),
                                    'cat-file', '--batch'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, start_new_session=True)
        process.stdin.write((head + '\n').encode('ascii'))
        process.stdin.close()  # one bounded request, no more batch commands
        deadline = time.monotonic() + _COMMIT_TIMEOUT
        budget = _COMMIT_HEADER_LIMIT + _COMMIT_META_LIMIT + 1
        data = bytearray()
        metadata = None
        object_size = None
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not selector.select(remaining):
                    raise Invalid()
                block = os.read(process.stdout.fileno(), min(4096, budget - len(data)))
                if not block:
                    raise Invalid()
                data.extend(block)
                if metadata is None:
                    cut = data.find(b'\n')
                    if cut < 0:
                        if len(data) > _COMMIT_META_LIMIT:
                            raise Invalid()
                    else:
                        if cut + 1 > _COMMIT_META_LIMIT:
                            raise Invalid()
                        metadata = bytes(data[:cut])
                        match = re.fullmatch(rb'([a-f0-9]{40}) commit ([1-9][0-9]{0,11})', metadata)
                        if match is None or match[1].decode('ascii') != head:
                            raise Invalid()
                        object_size = int(match[2])
                        if object_size > 1024 * 1024 * 1024:
                            raise Invalid()
                        del data[:cut + 1]
                        budget = _COMMIT_HEADER_LIMIT + 1
                if metadata is not None:
                    cut = data.find(b'\n\n')
                    if cut >= 0:
                        header = bytes(data[:cut + 2])
                        if len(header) > object_size:
                            raise Invalid()
                        return _parse_commit_header(header)
                    if len(data) > _COMMIT_HEADER_LIMIT:
                        raise Invalid()
                if len(data) >= budget:
                    raise Invalid()
    except (OSError, ValueError, TypeError, OverflowError, subprocess.SubprocessError):
        raise Invalid() from None
    finally:
        if process is not None:
            # Git may still be writing the unused message. End only this owned
            # local cat-file PID, then reap it; no global process matching/signals.
            cleanup_failed = False
            try:
                before_cleanup = process.poll()
                if before_cleanup is None:
                    process.kill()
                code = process.wait(timeout=_COMMIT_REAP_TIMEOUT)
                if code != 0 and not (before_cleanup is None and code == -signal.SIGKILL):
                    cleanup_failed = True
            except (OSError, subprocess.SubprocessError):
                cleanup_failed = True
            finally:
                for stream in (process.stdin, process.stdout):
                    if stream is not None:
                        try:
                            stream.close()
                        except OSError:
                            cleanup_failed = True
            if cleanup_failed:
                raise Invalid() from None


def cli_binding(repo, head):
    """Ordinary CI: bind checkout and source to the actual checked Git object and
    the trusted Actions event. An absent/unsupported context never guesses a SHA.
    Fixed-three rounds use their existing checked dual-SHA report instead.
    """
    sha(head)
    def git(*args):
        try:
            done = subprocess.run(['git', '--no-replace-objects', '--no-optional-locks', '-C', str(repo), *args],
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10, check=False)
            if done.returncode or type(done.stdout) is not bytes or len(done.stdout) > 256:
                raise Invalid()
            return done.stdout.decode('ascii', errors='strict').strip()
        except (OSError, ValueError, UnicodeError, subprocess.SubprocessError):
            raise Invalid() from None
    if git('rev-parse', 'HEAD') != head or os.environ.get('GITHUB_SHA') != head:
        raise Invalid()
    event = os.environ.get('GITHUB_EVENT_NAME')
    if event in ('push', 'workflow_dispatch'):
        return head
    if event != 'pull_request':
        raise Invalid()
    # Do not read the event payload or arbitrary paths: a normal PR checkout is
    # the two-parent merge object. Its second parent is the source being tested.
    parents = _commit_parents(repo, head)
    return sha(parents[1])
