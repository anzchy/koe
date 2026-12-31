#!/usr/bin/env python3
"""Issue #60: collect bounded timer evidence from the real Kit + Store suite.

Three rounds are fixed in advance. Every round is kept and any failed or
incomplete round makes the command fail. A pass is not a diagnosis: the root
cause stays UNKNOWN in the report either way. Raw output stays in private
directories; only a closed-schema JSON file is written to the output folder.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import re
import signal
import secrets
import stat
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple, Optional

from apple_environment import EnvironmentFailure, tool_environment
import realclock_observation as realclock
import ci_attribution as attribution
from verify_package_locks import PackageLockFailure, _read, swift_summary, verify_lock, verify_production_locks
from verify_swift_execution import verify_execution

ROUNDS = 3
SECONDS = 60
ROUND_DEADLINE = 480
PREPARE_DEADLINE = 1500
OUTPUT_LIMIT = 4 * 1024 * 1024  # both raw streams together
REPORT_NAME = 'ci60-timer-diagnostics.json'
REPORT_LIMIT = 512 * 1024
DOMAINS = ('KoeKitTests', 'KoeStoreTests')
REQUIRED_SUITES = ('DownloadProgressTests', 'DownloadR1ControlTests', 'DownloadR2InvalidationTests', 'DownloadQueueOrderingTests')
KIT = 'apps/apple/KoeKit'
STRICT = ('-Xswiftc', '-swift-version', '-Xswiftc', '6', '-Xswiftc', '-strict-concurrency=complete')

SETUP_REASONS = ('NONE', 'INTERNAL', 'INTERRUPTED', 'PLATFORM', 'CHECKOUT', 'LOCKS', 'RESOLVE', 'KOECLI_BUILD',
                 'PR46_HOST_BUILD', 'KOEKIT_BUILD', 'RETENTION_HELPER_BUILD', 'HELPER_MISSING', 'INVENTORY', 'CLEANUP_UNVERIFIED')
ROUND_REASONS = ('NONE', 'NOT_RUN', 'DEADLINE', 'OUTPUT_LIMIT', 'INTERRUPTED', 'TESTS_FAILED', 'NOT_VERIFIED',
                 'PROCESSES_LEFT_RUNNING', 'CLEANUP_UNVERIFIED')
DIAGNOSTIC_STATES = ('NOT_RUN', 'OK', 'MISSING', 'DUPLICATE', 'INVALID')
STATUSES = ('RUNNING', 'SETUP_FAILED', 'ROUND_FAILED', 'EVIDENCE_INCOMPLETE', 'ALL_ROUNDS_PASSED')
PROGRESS = ('notArmed', 'sleeping', 'cancelled', 'awakened', 'deadlineChecked', 'cleanupEntered', 'cleanupReturned', 'reportObserved')
STAGES = ('sleepEntered', 'sleepReturned', 'sleepCancelled', 'clockRead', 'endEntered', 'endReturned', 'watchdogExpired', 'reportObserved')
STEPS = ('firstReportSeen', 'verifierHeld', 'operationThrew', 'operationFinished')
ERRORS = ('none', 'invalidSize', 'invalidTransfer', 'invalidOgg', 'missingCompletion', 'stalled', 'completionTimeout',
          'storageFailure', 'cancelled', 'staleAttempt', 'sendUnconfirmed', 'reselectRequired', 'stateUnknown', 'busy',
          'invalidOrder', 'watchdog', 'cancellation', 'otherError')
ORIGINAL_STAGES = ('timerNotAtClock', 'sleeping', 'awakened', 'deadlineRead', 'failureRecorded', 'cleanupEntered', 'cleanupReturned', 'reportPublished')
ORIGINAL_TIMES = ('waitStarted', 'waitEnded', 'lastPoll', *ORIGINAL_STAGES[1:])
EXECUTOR_VIEWS = ('NOT_APPLICABLE', 'POOL_WIDE_DELAY', 'POOL_RESPONSIVE', 'UNRESOLVED')
ISSUE_KINDS = ('caughtError', 'expectation', 'recorded', 'timeLimit', 'other')
CAUGHT = ('DownloadTestTimeout', 'CancellationError')
SUMMARY_KINDS = ('unknown', 'caught-error', 'expectation')
SUMMARY_REASONS = ('SWIFT_ISSUE', 'SWIFT_TEST_FAILURE')
MAX_ISSUES = 128
MAX_METHODS = 128


class Unsafe(ValueError):
    """Carries no detail: rejected content must not reach a message."""


class SetupFailure(Exception):
    def __init__(self, reason):
        self.reason = reason if reason in SETUP_REASONS else 'INTERNAL'


# Closed schema ---------------------------------------------------------------
def integer(low=0, high=10_000_000):
    def check(value):
        if type(value) is not int or not low <= value <= high:
            raise Unsafe()
    return check


def boolean(value):
    if type(value) is not bool:
        raise Unsafe()


def one_of(*names):
    def check(value):
        if type(value) is not str or value not in names:
            raise Unsafe()
    return check


def pattern(text):
    compiled = re.compile(text)

    def check(value):
        if type(value) is not str or not compiled.fullmatch(value):
            raise Unsafe()
    return check


def optional(check):
    return lambda value: None if value is None else check(value)


def record(fields, missing=()):
    def check(value):
        if type(value) is not dict or not set(value) <= set(fields) or set(fields) - set(value) - set(missing):
            raise Unsafe()
        for key, item in value.items():
            fields[key](item)
    return check


def rows(check, limit):
    def whole(value):
        if type(value) is not list or len(value) > limit:
            raise Unsafe()
        for item in value:
            check(item)
    return whole


COUNT = integer()
PROBE_ROUND = record(dict(round=integer(1), timedOut=boolean, stageAtWatchdog=one_of(*PROGRESS), reportedLater=boolean,
    failureCount=COUNT, onlyStalled=boolean, attempts=COUNT, droppedEvents=COUNT,
    milliseconds=record({name: integer(0, 3_600_000) for name in STAGES}, missing=STAGES)), missing=('stageAtWatchdog',))
PROBE = record(dict(schema=integer(2, 2), settings=record(dict(seconds=integer(SECONDS, SECONDS), held=integer(0, 0), width=integer(1, 1024))),
    occupied=integer(0, 0), rounds=integer(1), timeouts=COUNT, unreported=COUNT, slowestMs=integer(0, 3_600_000),
    executor=record(dict(submitted=COUNT, started=COUNT, over1s=COUNT, over5s=COUNT, maxDelayMs=integer(0, 3_600_000), maxChildren=COUNT)),
    retained=rows(PROBE_ROUND, 32)))
CONTROL = record(dict(schema=integer(1, 1), firstRetries=boolean, step=one_of(*STEPS), error=one_of(*ERRORS)))
MILLISECONDS = integer(0, 3_600_000)
ORIGINAL = record(dict(schema=integer(1, 1), outcome=one_of('passed', 'watchdog', 'otherError'), stage=one_of(*ORIGINAL_STAGES),
    reportedLater=boolean, priority=integer(0, 255), polls=COUNT, droppedEvents=COUNT, maxChildren=integer(0, 256),
    milliseconds=record({name: MILLISECONDS for name in ORIGINAL_TIMES}, missing=ORIGINAL_STAGES[1:]),
    canaries=rows(record(dict(submitted=MILLISECONDS, started=MILLISECONDS), missing=('started',)), 256)), missing=('reportedLater',))
VERSION = pattern(r'[0-9]{1,3}(?:\.[0-9]{1,3}){1,2}')
SHA = pattern(r'[a-f0-9]{40}')


def reporter(methods=None, files=None, version=3):
    """`methods`/`files` bind names to the checked-out source. Without them only
    the identifier grammar is checked, and `validate` always supplies them."""
    def name(known, grammar):
        shape = pattern(grammar)

        def check(value):
            shape(value)
            if known is not None and value not in known:
                raise Unsafe()
        return check
    method = name(methods, r'[A-Za-z_][A-Za-z0-9_]{0,119}')
    source = name(files, r'[A-Za-z_][A-Za-z0-9_]{0,119}\.swift')
    issue = record(dict(method=method, file=source, line=integer(1, 100_000), kind=one_of(*ISSUE_KINDS),
                        caught=one_of('NONE', 'OTHER', *CAUGHT), parameterised=boolean))
    summary = record(dict(available=boolean, truncated=boolean, records=rows(record(dict(
        reason=one_of(*SUMMARY_REASONS), method=method, kind=one_of(*SUMMARY_KINDS), caught=one_of(*CAUGHT)),
        missing=('method', 'kind', 'caught')), 64)))
    row_fields = dict(round=integer(1, ROUNDS), started=boolean, passed=boolean, reason=one_of(*ROUND_REASONS),
        exitCode=optional(integer(-255, 255)), seconds=integer(0, 7200), outputTruncated=boolean,
        processesToClean=optional(COUNT), processesSurviving=optional(COUNT), cleanupVerified=boolean,
        products=integer(0, 1000), executed=COUNT, failedMethods=rows(method, MAX_METHODS), failedMethodCount=COUNT,
        inventoryMatches=boolean, requiredSuitesPresent=boolean, canonicalVerified=boolean,
        issues=rows(issue, MAX_ISSUES), issuesReported=optional(COUNT), issuesUnparsed=COUNT, issuesComplete=boolean,
        summary=summary, probeState=one_of(*DIAGNOSTIC_STATES), probe=optional(PROBE),
        controlState=one_of(*DIAGNOSTIC_STATES), control=rows(CONTROL, 16),
        originalState=one_of(*DIAGNOSTIC_STATES), original=optional(ORIGINAL), executorView=one_of(*EXECUTOR_VIEWS))
    if version in (4, 5):
        row_fields['realclock'] = optional(realclock.validate_envelope)
    if version == 5:
        row_fields['attribution'] = attribution.validate_public
    row = record(row_fields)
    return record(dict(schema=integer(version, version), issue=integer(60, 60), environment=one_of('target', 'local'),
        rootCause=one_of('UNKNOWN'), status=one_of(*STATUSES), setupReason=one_of(*SETUP_REASONS),
        checkoutHead=optional(SHA), sourceHead=optional(SHA), macOS=optional(VERSION), xcode=optional(VERSION), swift=optional(VERSION),
        buildSystem=one_of('default', 'native'), plannedRounds=integer(ROUNDS, ROUNDS), probeSeconds=integer(SECONDS, SECONDS),
        prepareSteps=COUNT, prepareStepsCleaned=COUNT, prepareProcessesToClean=COUNT,
        inventory=COUNT, rounds=rows(row, ROUNDS)))


def strict_json(data, limit):
    def unique(pairs):
        out = {}
        for key, value in pairs:
            if key in out:
                raise Unsafe()
            out[key] = value
        return out

    def constant(_):
        raise Unsafe()
    if len(data) > limit:
        raise Unsafe()
    try:
        return json.loads(data.decode('utf-8', errors='strict'), object_pairs_hook=unique, parse_constant=constant)
    except (ValueError, RecursionError):
        raise Unsafe() from None


def check_report(report, methods, files):
    # Validate the root before using dict methods. Normalize every malformed
    # report rejection to the bounded public exception, never its raw value.
    if type(report) is not dict:
        raise Unsafe()
    try:
        return _check_report(report, methods, files)
    except (Unsafe, realclock.Invalid, ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
        raise Unsafe() from None


def _check_report(report, methods, files):
    if type(report.get('schema')) is not int or report['schema'] not in (3, 4, 5):
        raise Unsafe()
    try:
        reporter(methods, files, report['schema'])(report)
        if report['schema'] in (4, 5):
            for row in report['rounds']:
                if not row['started'] and row['realclock'] is not None:
                    raise Unsafe()
                if row['started'] and row['realclock'] is None:
                    raise Unsafe()
                if row['realclock'] is not None and (row['realclock']['checkoutHead'] != report['checkoutHead'] or row['realclock']['sourceHead'] != report['sourceHead']):
                    raise Unsafe()
    except (realclock.Invalid, TypeError, KeyError, RecursionError):
        raise Unsafe() from None
    if report['schema'] == 5:
        for row in report['rounds']:
            expected = attribution.original_outcome(row['realclock'])
            if row['attribution']['outcome'] != expected:
                raise Unsafe()
            if not row['started'] and row['attribution'] != attribution.unavailable():
                raise Unsafe()
    if [row['round'] for row in report['rounds']] != list(range(1, ROUNDS + 1)):
        raise Unsafe()
    if report['status'] == 'ALL_ROUNDS_PASSED' and conclude(report) != 'ALL_ROUNDS_PASSED':
        raise Unsafe()
    if report['prepareStepsCleaned'] > report['prepareSteps']:
        raise Unsafe()
    # A round can only have run on a known checkout and platform, after a finished
    # preparation. Of the setup failures, only these two can still follow a round.
    if (executed_a_round(report) or report['status'] == 'ALL_ROUNDS_PASSED') and (
            None in (report['checkoutHead'], report['macOS'], report['xcode'], report['swift'])
            or not report['prepareSteps'] or not report['inventory']
            or report['setupReason'] not in ('NONE', 'INTERNAL', 'INTERRUPTED')):
        raise Unsafe()
    if any(row['inventoryMatches'] and not (row['started'] and row['executed'] == report['inventory']) for row in report['rounds']):
        raise Unsafe()
    blocked = report['prepareStepsCleaned'] != report['prepareSteps']
    for row in report['rounds']:
        # Verified means exactly "looked again and found none"; an unknown count
        # is null. Nothing may start after a clean-up that was not verified.
        if row['cleanupVerified'] and (row['processesSurviving'] != 0 or row['processesToClean'] is None) or row['started'] and blocked:
            raise Unsafe()
        blocked = blocked or row['started'] and not row['cleanupVerified']
    if any(row['passed'] != row_passed(row) or row['executorView'] != executor_view(row['original']) for row in report['rounds']):
        raise Unsafe()
    data = (json.dumps(report, sort_keys=True, indent=1) + '\n').encode()
    if len(data) > REPORT_LIMIT:
        raise Unsafe()
    return data


def executed_a_round(report):
    return any(row['started'] for row in report['rounds'])


def check_heads(report, expected_head, source_head):
    """The report must be about the commits this job was asked to test."""
    if source_head is not None and report['sourceHead'] != source_head:
        raise Unsafe()
    if expected_head is None or report['checkoutHead'] == expected_head:
        return
    # Failure evidence only: preparation stopped before the checkout was read, or
    # because it was the wrong one. Neither can carry a step or a round.
    early = report['status'] == 'SETUP_FAILED' and not report['prepareSteps'] and not executed_a_round(report)
    unread = report['checkoutHead'] is None and report['setupReason'] in ('PLATFORM', 'CHECKOUT', 'INTERNAL', 'INTERRUPTED')
    if not early or not (unread or report['setupReason'] == 'CHECKOUT'):
        raise Unsafe()


def row_passed(row):
    """One definition of a pass, recomputed when the file is validated."""
    if 'realclock' in row:
        observation = row['realclock']
        if observation is None:
            return False
        try:
            realclock.validate_envelope(observation)
        except (realclock.Invalid, TypeError, KeyError):
            return False
        if observation['status'] != 'available' or observation['window']['outcome'] != 'passed':
            return False
    return (row['started'] and row['reason'] == 'NONE' and row['exitCode'] == 0 and row['canonicalVerified']
            and row['products'] == 1 and row['inventoryMatches'] and row['requiredSuitesPresent'] and row['executed'] > 0
            and not row['failedMethodCount'] and not row['issues'] and not row['issuesUnparsed'] and row['issuesComplete']
            and row['cleanupVerified'] and row['processesSurviving'] == 0 and row['processesToClean'] == 0
            and not row['outputTruncated'] and row['probeState'] == 'OK' and row['probe'] is not None
            and not row['probe']['timeouts'] and not row['probe']['unreported']
            and row['controlState'] == 'OK' and control_complete(row['control'])
            and row['originalState'] == 'OK' and row['original'] is not None and row['original']['outcome'] == 'passed')


def executor_view(value):
    """Was the shared pool slow during the original method's own failed wait?

    Fixed before any data was seen. It says nothing about who occupied the pool,
    and anything between the two clear cases stays UNRESOLVED.
    """
    if value is None or value['outcome'] != 'watchdog':
        return 'NOT_APPLICABLE'
    begun, ended = value['milliseconds']['waitStarted'], value['milliseconds']['waitEnded']
    window = ended - begun
    waits = [(c['submitted'], min(c.get('started', ended), ended)) for c in value['canaries'] if c['submitted'] <= ended]
    waits = sorted(wait for wait in waits if wait[1] >= begun)
    if window < 5000 or value['droppedEvents'] or not waits:
        return 'UNRESOLVED'
    longest, covered, reach = max(end - start for start, end in waits), 0, begun
    for start, end in waits:
        if end - start >= 500 and end > max(start, reach):
            covered += end - max(start, reach)
            reach = end
    if longest >= 1000 and covered >= 0.8 * window:
        return 'POOL_WIDE_DELAY'
    # The target sampled about every 180 ms, not 100; gaps would hide a delay.
    points = [begun, *(start for start, _ in waits if start > begun), ended]
    if longest <= 250 and max(b - a for a, b in zip(points, points[1:])) <= 500:
        return 'POOL_RESPONSIVE'
    return 'UNRESOLVED'


def control_complete(lines):
    expected = {(flag, step) for flag in (True, False) for step in ('firstReportSeen', 'verifierHeld', 'operationFinished')}
    return (len(lines) == len(expected) and {(r['firstRetries'], r['step']) for r in lines} == expected
            and all(r['error'] == 'none' for r in lines))


# Reading one round -----------------------------------------------------------
def marked_lines(raw, prefix, check, limit):
    """Strict lines carrying `prefix`. Any other use of it invalidates them all."""
    marker = prefix.encode()
    found = []
    for line in raw.split(b'\n'):
        if marker not in line:
            continue
        if not line.startswith(marker + b' ') or line.count(marker) != 1:
            return 'INVALID', []
        try:
            value = strict_json(line[len(marker) + 1:], 64 * 1024)
            check(value)
        except Unsafe:
            return 'INVALID', []
        found.append(value)
        if len(found) > limit:
            return 'INVALID', []
    return ('OK' if found else 'MISSING'), found


ANSI = re.compile(r'\x1b\[[0-?]*[ -/]*[@-~]')
# Unlike the shared summary, this also reads parameterised tests, which print
# "with 1 argument name → value" before the location. Values are never kept.
ISSUE = re.compile(r'\s*✘ Test ([A-Za-z_][A-Za-z0-9_]{0,119})\([A-Za-z0-9_,: ]*\) recorded an issue'
                   r'( with [1-9][0-9]? arguments? .{0,512})? at ([A-Za-z_][A-Za-z0-9_]{0,119}\.swift):([1-9][0-9]{0,5}):[1-9][0-9]{0,5}: (.*)')
TOTAL = re.compile(r'(?m)^\s*✘ Test run with \d+ tests? in [^\n]*? with ([0-9]{1,6}) issues?\b')


def read_issues(text, methods, files):
    issues, unparsed = [], 0
    for line in ANSI.sub('', text).splitlines():
        if ' recorded an issue' not in line:
            continue
        match = ISSUE.fullmatch(line)
        if not match or match[1] not in methods or not 1 <= int(match[4]) <= files.get(match[3], 0):
            unparsed += 1
            continue
        detail, kind, caught = match[5], 'other', 'NONE'
        if detail.startswith('Caught error: '):
            kind, name = 'caughtError', detail[len('Caught error: '):]
            caught = name[:-2] if name.endswith('()') and name[:-2] in CAUGHT else 'OTHER'
        elif detail.startswith('Expectation failed: '):
            kind = 'expectation'
        elif detail.startswith('Issue recorded'):
            kind = 'recorded'
        elif detail.startswith('Time limit was exceeded'):
            kind = 'timeLimit'
        issues.append(dict(method=match[1], file=match[3], line=int(match[4]), kind=kind, caught=caught, parameterised=bool(match[2])))
    total = TOTAL.findall(ANSI.sub('', text))
    reported = int(total[0]) if len(total) == 1 else None
    return issues, unparsed, reported


def read_xunit(directory):
    """Identities and failed identities; stricter acceptance stays with verify_execution."""
    import xml.etree.ElementTree as ET
    identities, failed = [], []
    for path in sorted(directory.glob('*.xml')):
        raw = _read(path)
        if b'<!DOCTYPE' in raw.upper() or b'<!ENTITY' in raw.upper():
            raise ValueError()
        for case in ET.fromstring(raw).iter('testcase'):
            name = (case.get('classname', ''), case.get('name', ''))
            identities.append(name)
            if len(case):
                failed.append(name)
    return identities, failed


def read_summary(repo, log, head, exit_code, methods, run=subprocess.run):
    """The unchanged shared summary, reduced to closed names."""
    empty = dict(available=False, truncated=False, records=[])
    try:
        done = run([sys.executable, '-B', str(repo / 'tools/ci/shared_failure_summary.py'), '--repo', str(repo),
                    '--log', str(log), '--head', head, '--exit-code', str(exit_code)],
                   cwd=repo, capture_output=True, timeout=120, check=False)
        value = strict_json(done.stdout, 65536)
        if value['status'] != 'available':
            return empty
        out = []
        for failure in value['failures']:
            for item in failure['records']:
                if item.get('reason') not in SUMMARY_REASONS:
                    continue
                row = dict(reason=item['reason'])
                if item.get('test_id') in methods:
                    row['method'] = item['test_id']
                if item.get('issue_kind') in SUMMARY_KINDS:
                    row['kind'] = item['issue_kind']
                if item.get('exception') in CAUGHT:
                    row['caught'] = item['exception']
                out.append(row)
        return dict(available=True, truncated=bool(value['truncated']) or len(out) > 64, records=out[:64])
    except (Unsafe, OSError, ValueError, KeyError, TypeError, AttributeError, subprocess.SubprocessError):
        return empty


def blank_round(number):
    return dict(round=number, started=False, passed=False, reason='NOT_RUN', exitCode=None, seconds=0, outputTruncated=False,
        processesToClean=None, processesSurviving=None, cleanupVerified=False, products=0, executed=0, failedMethods=[], failedMethodCount=0, inventoryMatches=False,
        requiredSuitesPresent=False, canonicalVerified=False, issues=[], issuesReported=None, issuesUnparsed=0, issuesComplete=False,
        summary=dict(available=False, truncated=False, records=[]), probeState='NOT_RUN', probe=None, controlState='NOT_RUN', control=[],
        originalState='NOT_RUN', original=None, executorView='NOT_APPLICABLE')


def read_round(row, repo, directory, xunit, head, inventory, methods, files, summarise=read_summary, source_head=None, attribution_context=None):
    stdout, stderr = (directory / 'stdout').read_bytes(), (directory / 'stderr').read_bytes()
    log = directory / 'command.log'  # name and private 0700 parent required by the shared summary
    log.write_bytes(stdout + b'\n' + stderr)
    log.chmod(0o600)
    if 'realclock' in row:
        row['realclock'] = realclock.collect(repo, stdout + b'\n' + stderr, head, source_head)
    if 'attribution' in row:
        context = attribution_context
        if context is None:
            row['attribution'] = attribution.unavailable('MISSING', attribution.original_outcome(row['realclock']))
        else:
            row['attribution'] = attribution.read(context['directory'], nonce=context['nonce'],
                expected_session=context['session'], cleanup_complete=context['cleanup_complete'],
                raw_window_log=stdout + b'\n' + stderr, original_envelope=row['realclock'])
    row['outputTruncated'] = len(stdout) + len(stderr) > 1024 * 1024 - 1  # the shared readers' limit
    try:
        text = log.read_bytes().decode('utf-8', errors='strict')
    except UnicodeError:
        text = None
    state, probes = marked_lines(stdout + b'\n' + stderr, 'KOE_TIMER_DIAGNOSTIC', PROBE, 2)
    row['probeState'] = 'DUPLICATE' if len(probes) > 1 else state
    row['probe'] = probes[0] if len(probes) == 1 else None
    row['controlState'], row['control'] = marked_lines(stdout + b'\n' + stderr, 'KOE_TIMER_CONTROL', CONTROL, 16)
    state, originals = marked_lines(stdout + b'\n' + stderr, 'KOE_TIMER_ORIGINAL', ORIGINAL, 2)
    row['originalState'] = 'DUPLICATE' if len(originals) > 1 else state
    row['original'] = originals[0] if len(originals) == 1 else None
    row['executorView'] = executor_view(row['original'])
    if text is not None:
        found, row['issuesUnparsed'], row['issuesReported'] = read_issues(text, methods, files)
        row['issues'] = found[:MAX_ISSUES]
        if row['exitCode'] == 0:
            row['issuesComplete'] = not found and not row['issuesUnparsed']
        else:
            row['issuesComplete'] = (row['issuesReported'] == len(found) and not row['issuesUnparsed'] and len(found) <= MAX_ISSUES)
        row['products'] = min(len(swift_summary(text)['products']), 1000)
    try:
        identities, failed = read_xunit(xunit)
        row['executed'] = len(identities)
        row['inventoryMatches'] = bool(identities) and len(identities) == len(set(identities)) and set(identities) == inventory
        present = {suite.split('.')[-1] for suite, _ in identities}
        row['requiredSuitesPresent'] = set(REQUIRED_SUITES) <= present
        names = [name.split('(')[0] for _, name in failed]
        row['failedMethodCount'] = len(names)
        row['failedMethods'] = [name for name in names if name in methods][:MAX_METHODS]
        if text is not None:
            verify_execution(text, xunit / 'execution.xml', DOMAINS)
            row['canonicalVerified'] = True
    except (PackageLockFailure, ValueError, SyntaxError, OSError):
        pass  # flags above stay false, so the round cannot pass
    if row['reason'] == 'NONE' and row['exitCode'] != 0:
        row['reason'] = 'TESTS_FAILED'
        row['summary'] = summarise(repo, log, head, row['exitCode'], methods)
    row['passed'] = row_passed(row)
    # Only an otherwise unexplained round gets a clean-up reason, so a deadline,
    # an output limit or a test failure stays visible. The fields always say it.
    if row['reason'] == 'NONE' and not row['passed']:
        row['reason'] = ('CLEANUP_UNVERIFIED' if not row['cleanupVerified'] else
                         'PROCESSES_LEFT_RUNNING' if row['processesToClean'] else 'NOT_VERIFIED')


# Processes -------------------------------------------------------------------
class ProcessListUnavailable(Exception):
    """Who is still running is unknown, which is never the same as nobody."""


class Cleanup(NamedTuple):
    needed: Optional[int]     # owned processes, besides the command itself, that had to be ended
    surviving: Optional[int]  # owned processes in the last listing; None when unknown
    verified: bool            # the command was reaped and a final listing found none


class Outcome(NamedTuple):
    code: Optional[int]
    reason: str
    seconds: int
    cleanup: Cleanup


def process_table():
    """pid -> (parent, identity) for running processes; refuses a partial answer."""
    try:
        done = subprocess.run(['ps', '-axo', 'pid=,ppid=,stat=,lstart='], capture_output=True, text=True, timeout=20, check=False,
                              env=dict(PATH=os.environ.get('PATH', os.defpath), LC_ALL='C'))
    except (OSError, ValueError, subprocess.SubprocessError):
        raise ProcessListUnavailable() from None
    table = {}
    for line in done.stdout.splitlines():
        match = re.fullmatch(r'\s*([0-9]+)\s+([0-9]+)\s+(\S+)\s+(\S.*?)\s*', line)
        if not match:
            raise ProcessListUnavailable()
        if not match[3].startswith('Z'):  # already ended, only waiting for its parent
            table[int(match[1])] = (int(match[2]), match[4])
    if done.returncode or os.getpid() not in table:
        raise ProcessListUnavailable()
    return table


def owned_processes(process, known):
    """This command's session plus descendants seen now or earlier in this clean-up.

    `known` pins pid to start time, so a reused pid is never taken for ours. A
    process that left the session and lost its parent before the first listing
    cannot be linked to us and is outside this check.
    """
    table, leader = process_table(), process.pid
    if process.returncode is not None and leader in table and known.get(leader) != table[leader][1]:
        raise ProcessListUnavailable()  # the number was reused; its session is no longer proof
    owned = set()
    for pid, (_, identity) in table.items():
        try:
            if os.getsid(pid) == leader or known.get(pid) == identity:
                owned.add(pid)
        except ProcessLookupError:
            continue
        except OSError:
            raise ProcessListUnavailable() from None
    grew = True
    while grew:
        found = {pid for pid, (parent, _) in table.items() if parent in owned} - owned
        owned |= found
        grew = bool(found)
    owned.discard(os.getpid())
    known.update((pid, table[pid][1]) for pid in owned)
    return owned


def stop_session(process):
    """Bounded: ends owned processes only, then proves the result or says it cannot."""
    leader, known, needed = process.pid, {}, set()
    try:
        alive = owned_processes(process, known)
        for attempt in range(30):
            needed |= alive - {leader}
            if not alive:
                break
            for pid in alive:
                try:
                    os.kill(pid, signal.SIGTERM if attempt < 5 else signal.SIGKILL)
                except OSError:
                    pass  # gone, or still listed below as surviving
            time.sleep(0.1)
            process.poll()
            alive = owned_processes(process, known)
        return Cleanup(len(needed), len(alive), not alive and reaped(process))
    except ProcessListUnavailable:
        # The unreaped command itself is certainly ours; nothing else is provable.
        if process.poll() is None:
            process.kill()
        reaped(process)
        return Cleanup(len(needed) or None, None, False)


def reaped(process):
    try:
        process.wait(timeout=10)
        return True
    except subprocess.TimeoutExpired:
        return False


def execute(argv, *, cwd, env, directory, deadline, limit=OUTPUT_LIMIT, on_launch=None):
    """Clean-up is reported beside the exit code and reason and never replaces them."""
    started, reason = time.monotonic(), 'NONE'
    with open(directory / 'stdout', 'xb') as out, open(directory / 'stderr', 'xb') as err:
        process = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=True)
        try:
            if on_launch is not None:
                try:
                    on_launch(process.pid)  # start_new_session=True: this is SID, NOT helper PID
                except Exception:
                    pass  # missing binding fails observation only; original command still runs
            while process.poll() is None:
                if time.monotonic() - started > deadline:
                    reason = 'DEADLINE'
                    break
                if os.fstat(out.fileno()).st_size + os.fstat(err.fileno()).st_size > limit:
                    reason = 'OUTPUT_LIMIT'
                    break
                time.sleep(0.2)
        except KeyboardInterrupt:
            reason = 'INTERRUPTED'
        finally:
            finished = process.poll() is not None
            cleanup = stop_session(process)
    if finished and os.path.getsize(directory / 'stdout') + os.path.getsize(directory / 'stderr') > limit:
        reason = 'OUTPUT_LIMIT'
    return Outcome(process.returncode if finished else None, reason, int(time.monotonic() - started), cleanup)


# Preparation -----------------------------------------------------------------
def private_directory(parent):
    path = Path(tempfile.mkdtemp(prefix='koe-apple-ci.', dir=parent))  # 0700, new, and never reused
    return path


def base_environment(scratch):
    """Rebuilt from scratch: nothing else from the caller's environment passes."""
    allowed = tool_environment()
    out = {key: allowed[key] for key in ('PATH', 'DEVELOPER_DIR') if key in allowed}
    out.update(TMPDIR=str(scratch), MACOSX_DEPLOYMENT_TARGET='26.0', CLANG_MODULE_CACHE_PATH=str(scratch / 'modules'),
               SWIFTPM_MODULECACHE_OVERRIDE=str(scratch / 'modules'))
    return out


def round_environment(base, scratch, *, attribution_nonce=None):
    if attribution_nonce is None:
        return dict(base, TMPDIR=str(scratch), KOE_TIMER_DIAGNOSTIC_SECONDS=str(SECONDS))
    attribution.hexadecimal(attribution_nonce, 32)
    allowed = ('PATH', 'DEVELOPER_DIR', 'SDKROOT', 'MACOSX_DEPLOYMENT_TARGET',
               'CLANG_MODULE_CACHE_PATH', 'SWIFTPM_MODULECACHE_OVERRIDE')
    result = {key: base[key] for key in allowed if key in base}
    result.update(TMPDIR=str(scratch), KOE_TIMER_DIAGNOSTIC_SECONDS=str(SECONDS))
    result[attribution.NONCE_KEY] = attribution_nonce
    return result


def text_of(argv, env):
    done = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=120, check=False)
    return done.stdout if done.returncode == 0 else ''


def version(text, expression):
    match = re.search(expression, text)
    return match[1] if match else None


def source_index(repo):
    methods, files = set(), {}
    for path in sorted((repo / KIT / 'Tests').rglob('*.swift')):
        if path.is_symlink() or not path.is_file():
            continue
        text = path.read_text(encoding='utf-8')
        files[path.name] = max(files.get(path.name, 0), len(text.splitlines()))
        methods.update(re.findall(r'\bfunc\s+([A-Za-z_][A-Za-z0-9_]{0,119})\s*\(', text))
    return methods, files


def swift_options(swift):
    # 6.4 made a build system the default that runs each test target in its own
    # process. This only selects one; every round still has to prove one product.
    major, minor = (int(part) for part in swift.split('.')[:2])
    return ['--build-system', 'native'] if (major, minor) >= (6, 4) else []


class Session:
    def __init__(self, repo, output, *, target, expected_head, source_head, report_version=3):
        if type(report_version) is not int or report_version not in (3, 4, 5):
            raise Unsafe()
        self.repo, self.output, self.target, self.expected_head = repo, output, target, expected_head
        self.methods, self.files = source_index(repo)
        self.report = dict(schema=report_version, issue=60, environment='target' if target else 'local', rootCause='UNKNOWN', status='RUNNING',
            setupReason='NONE', checkoutHead=None, sourceHead=source_head, macOS=None, xcode=None, swift=None, buildSystem='default',
            plannedRounds=ROUNDS, probeSeconds=SECONDS,
            prepareSteps=0, prepareStepsCleaned=0, prepareProcessesToClean=0, inventory=0, rounds=[blank_round(n + 1) for n in range(ROUNDS)])
        if report_version in (4, 5):
            for row in self.report['rounds']:
                row['realclock'] = None
        if report_version == 5:
            for row in self.report['rounds']:
                row['attribution'] = attribution.unavailable()
        self.save()

    def _preserve_observations(self):
        # Only internal v4/v5 collection has the original window field. Legacy schema3 fixtures,
        # direct Sessions and historical validation remain exactly schema3.
        report = self.report
        if report['schema'] not in (4, 5):
            return
        for row in report['rounds']:
            if not row['started']:
                continue
            value = row.get('realclock')
            try:
                if value is None:
                    raise realclock.Invalid()
                realclock.validate_envelope(value)
                if value['checkoutHead'] != report['checkoutHead'] or value['sourceHead'] != report['sourceHead']:
                    raise realclock.Invalid()
            except (realclock.Invalid, TypeError, KeyError, AttributeError, RecursionError):
                row['realclock'] = realclock.unavailable(report['checkoutHead'], report['sourceHead'],
                                                        'MISSING' if value is None else 'INVALID')
            value = row['realclock']
            if value['status'] != 'available' or value['window']['outcome'] != 'passed':
                row['passed'] = False
                if row['reason'] == 'NONE':
                    row['reason'] = ('CLEANUP_UNVERIFIED' if not row['cleanupVerified'] else
                                     'PROCESSES_LEFT_RUNNING' if row['processesToClean'] else 'NOT_VERIFIED')
                elif row['reason'] == 'NOT_RUN' and report['setupReason'] in ('INTERRUPTED', 'INTERNAL'):
                    row['reason'] = 'INTERRUPTED' if report['setupReason'] == 'INTERRUPTED' else 'NOT_VERIFIED'
        if report['schema'] == 5:
            for row in report['rounds']:
                expected = attribution.original_outcome(row['realclock'])
                try:
                    attribution.validate_public(row['attribution'])
                    if row['attribution']['outcome'] != expected:
                        raise attribution.Invalid()
                except (ValueError, KeyError, TypeError, AttributeError, RecursionError):
                    row['attribution'] = attribution.unavailable('INVALID_WIRE', expected)
                if not row['started']:
                    row['attribution'] = attribution.unavailable()
        if report['status'] == 'ALL_ROUNDS_PASSED' and not all(row_passed(row) for row in report['rounds']):
            report['status'] = conclude(report)

    def save(self):
        """Validated on every write, so a cancelled job keeps earlier rounds."""
        self._preserve_observations()
        data = check_report(self.report, self.methods, self.files)
        part = self.output / ('.' + REPORT_NAME)
        part.write_bytes(data)
        os.replace(part, self.output / REPORT_NAME)

    def step(self, reason, argv, env):
        directory = private_directory(self.scratch)
        self.report['prepareSteps'] += 1
        code, why, seconds, cleanup = execute(argv, cwd=self.repo, env=env, directory=directory, deadline=PREPARE_DEADLINE)
        self.report['prepareStepsCleaned'] += cleanup.verified
        self.report['prepareProcessesToClean'] += cleanup.needed or 0
        print(json.dumps(dict(step=reason, passed=code == 0 and why == 'NONE', cleanupVerified=cleanup.verified, seconds=seconds)), flush=True)
        if why == 'INTERRUPTED':
            raise SetupFailure('INTERRUPTED')
        if code != 0 or why != 'NONE':
            raise SetupFailure(reason)
        if not cleanup.verified:
            raise SetupFailure('CLEANUP_UNVERIFIED')
        return directory

    def prepare(self):
        self.scratch = Path(tempfile.mkdtemp(prefix='koe-timer-diagnostics.')).resolve()
        self.env = env = base_environment(self.scratch)
        if platform.system() != 'Darwin':
            raise SetupFailure('PLATFORM')
        report = self.report
        report['checkoutHead'] = version(text_of(['git', '-C', str(self.repo), 'rev-parse', 'HEAD'], env), r'\A([a-f0-9]{40})\n\Z')
        if report['checkoutHead'] is None or self.expected_head not in (None, report['checkoutHead']):
            raise SetupFailure('CHECKOUT')
        if report['schema'] in (4, 5):
            try:
                realclock.sha(report['sourceHead'])
            except realclock.Invalid:
                raise SetupFailure('CHECKOUT') from None
        report['macOS'] = version(text_of(['sw_vers', '-productVersion'], env), r'\A([0-9]+\.[0-9]+(?:\.[0-9]+)?)\n\Z')
        report['xcode'] = version(text_of(['xcodebuild', '-version'], env), r'Xcode\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)')
        report['swift'] = version(text_of(['swift', '--version'], env), r'Swift\s+version\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)')
        if None in (report['macOS'], report['xcode'], report['swift']) or int(report['swift'].split('.')[0]) < 6:
            raise SetupFailure('PLATFORM')
        if self.target and (report['macOS'].split('.')[0] != '26' or report['xcode'].split('.')[0] != '26'):
            raise SetupFailure('PLATFORM')
        sdk = text_of(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], env).strip()
        if not Path(sdk).is_dir() or not Path(sdk).is_absolute():
            raise SetupFailure('PLATFORM')
        env['SDKROOT'] = sdk
        self.locks()
        locations = [item for name in ('cache', 'config', 'security') for item in ('--' + name + '-path', str(self.scratch / name))]
        common = ['--disable-automatic-resolution', *locations, *STRICT]
        self.native = swift_options(report['swift'])
        report['buildSystem'] = 'native' if self.native else 'default'
        for package in ('KoeKit', 'KoeCLI'):
            self.step('RESOLVE', ['swift', 'package', '--package-path', 'apps/apple/' + package, *locations, 'resolve'], env)
            self.locks()
        # Real helpers of this checkout, through the owners the normal CI uses.
        self.step('KOECLI_BUILD', ['swift', 'build', '--package-path', 'apps/apple/KoeCLI', *common], env)
        logs = private_directory(self.scratch)
        self.step('PR46_HOST_BUILD', [sys.executable, '-B', 'tools/ci/prepare_pr46_host.py', '--repo', str(self.repo), '--build',
                                      '--logs', str(logs), *locations], env)
        kit = ['--package-path', KIT, *self.native]
        self.step('KOEKIT_BUILD', ['swift', 'build', *kit, '--build-tests', *common], env)
        self.step('RETENTION_HELPER_BUILD', ['swift', 'build', *kit, '--product', 'RetentionProcessHarness', *common], env)
        for helper in ('apps/apple/KoeCLI/.build/debug/KoeCLI', KIT + '/.build/debug/RetentionProcessHarness',
                       '.koe-evidence/c2-pr46-r1-red/host/.build/debug/PR46Host'):
            if not os.access(self.repo / helper, os.X_OK):
                raise SetupFailure('HELPER_MISSING')
        self.locks()
        verify_lock(self.repo / '.koe-evidence/c2-pr46-r1-red/host/Package.resolved')
        # The compiled bundle's own list; no fixed method count is assumed.
        listing = self.step('INVENTORY', ['swift', 'test', 'list', *kit, '--skip-build', *common], env)
        self.inventory = read_inventory((listing / 'stdout').read_bytes())
        report['inventory'] = len(self.inventory)
        self.test = ['swift', 'test', *kit, '--skip-build', *common]
        self.save()

    def locks(self):
        try:
            if verify_production_locks(self.repo) is not True:
                raise SetupFailure('LOCKS')
        except PackageLockFailure:
            raise SetupFailure('LOCKS') from None

    def round(self, row):
        directory = private_directory(self.scratch)
        xunit, temporary = directory / 'xunit', directory / 'tmp'
        xunit.mkdir(mode=0o700)
        temporary.mkdir(mode=0o700)
        row['started'] = True
        context = None
        options = {}
        if self.report['schema'] == 5:
            nonce = secrets.token_hex(16)
            context = dict(directory=temporary, nonce=nonce, session=None, cleanup_complete=False)
            options['on_launch'] = lambda sid: context.update(session=sid)
            env = round_environment(self.env, temporary, attribution_nonce=nonce)
        else:
            env = round_environment(self.env, temporary)
        code, row['reason'], row['seconds'], cleanup = execute(
            [*self.test, '--xunit-output', str(xunit / 'execution.xml')], cwd=self.repo,
            env=env, directory=directory, deadline=ROUND_DEADLINE, **options)
        row.update(exitCode=code, processesToClean=cleanup.needed, processesSurviving=cleanup.surviving, cleanupVerified=cleanup.verified)
        if context is not None:
            context['cleanup_complete'] = (cleanup.verified and cleanup.surviving == 0 and cleanup.needed is not None)
        read_round(row, self.repo, directory, xunit, self.report['checkoutHead'], self.inventory, self.methods, self.files,
                   source_head=self.report['sourceHead'], **(dict(attribution_context=context) if context is not None else {}))

    def run(self):
        report = self.report
        try:
            self.prepare()
            for row in report['rounds']:
                self.round(row)
                self.save()
                print(json.dumps({key: row[key] for key in ('round', 'passed', 'reason', 'executed', 'failedMethodCount', 'probeState', 'cleanupVerified')}), flush=True)
                if row['reason'] == 'INTERRUPTED' or not row['cleanupVerified']:
                    break
        except SetupFailure as failure:
            report['setupReason'] = failure.reason
        except KeyboardInterrupt:
            report['setupReason'] = 'INTERRUPTED'
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError, EnvironmentFailure):
            report['setupReason'] = 'INTERNAL'
        self._preserve_observations()
        report['status'] = conclude(report)
        self.save()
        return 0 if report['status'] == 'ALL_ROUNDS_PASSED' else 78 if report['status'] == 'SETUP_FAILED' else 1


def read_inventory(raw):
    out = set()
    for line in raw.decode('utf-8', errors='strict').splitlines():
        if not line.startswith(DOMAINS):
            continue  # tool chatter; every round is still compared with this set
        match = re.fullmatch(r'((?:' + '|'.join(DOMAINS) + r')\.[A-Za-z_][A-Za-z0-9_.]{0,200})/([A-Za-z_][A-Za-z0-9_]{0,119}\([A-Za-z0-9_:]{0,200}\))', line)
        if not match or (match[1], match[2]) in out:
            raise SetupFailure('INVENTORY')
        out.add((match[1], match[2]))
    if {suite.split('.')[0] for suite, _ in out} != set(DOMAINS):
        raise SetupFailure('INVENTORY')
    return out


def conclude(report):
    if report['setupReason'] != 'NONE' or report['prepareStepsCleaned'] != report['prepareSteps']:
        return 'SETUP_FAILED'
    if all(row_passed(row) for row in report['rounds']):
        return 'ALL_ROUNDS_PASSED'
    # Real test failures outrank missing evidence, but both fail the command.
    if any(row['reason'] in ('TESTS_FAILED', 'DEADLINE') for row in report['rounds']):
        return 'ROUND_FAILED'
    return 'EVIDENCE_INCOMPLETE'


def validate(repo, output, expected_head=None, source_head=None, require_version=None):
    """Upload gate: exactly one regular file, and it satisfies the closed schema."""
    if [path.name for path in output.iterdir()] != [REPORT_NAME]:
        raise Unsafe()
    info = (output / REPORT_NAME).lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size > REPORT_LIMIT:
        raise Unsafe()
    data = (output / REPORT_NAME).read_bytes()
    value = strict_json(data, REPORT_LIMIT)
    checked = check_report(value, *source_index(repo))
    if require_version is not None and (type(require_version) is not int or require_version not in (3, 4, 5) or value['schema'] != require_version):
        raise Unsafe()
    if checked != data:
        raise Unsafe()
    check_heads(value, expected_head, source_head)
    return value


def schema_version(value):
    if value not in ('3', '4', '5'):
        raise argparse.ArgumentTypeError('schema required')
    return int(value)


def commit(value):
    if not re.fullmatch(r'[a-f0-9]{40}', value):
        raise argparse.ArgumentTypeError('commit required')
    return value


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('run', 'validate'))
    parser.add_argument('--output', type=Path, required=True, help='new folder that will hold only the safe report')
    parser.add_argument('--attribution', action='store_true', help='explicit frozen private-sidecar experiment/schema5')
    parser.add_argument('--local', action='store_true', help='allow a Mac other than the target; labelled local in the report')
    parser.add_argument('--expected-head', type=commit)
    parser.add_argument('--source-head', type=commit)
    parser.add_argument('--require-version', type=schema_version, choices=(3, 4, 5), help='explicit validation/publication schema gate')
    args = parser.parse_args(argv)
    repo, output = Path.cwd().resolve(), Path(os.path.abspath(args.output))
    try:
        if args.action == 'validate':
            if args.attribution:
                raise Unsafe()
            value = validate(repo, output, args.expected_head, args.source_head, require_version=args.require_version)
            print(json.dumps(dict(check='timer-diagnostics-report', safe=True, status=value['status'], rootCause='UNKNOWN')))
            return 0
        if args.require_version is not None:
            raise Unsafe()  # Collection always uses current schema4, never a requested downgrade.
        if not (repo / KIT / 'Package.swift').is_file():
            raise Unsafe()
        output.parent.mkdir(mode=0o700, exist_ok=True)
        output.mkdir(mode=0o700)  # exclusive: an old report can never be uploaded as new
        signal.signal(signal.SIGTERM, signal.default_int_handler)
        session = Session(repo, output, target=not args.local, expected_head=args.expected_head, source_head=args.source_head, report_version=5 if args.attribution else 4)
        code = session.run()
        print(json.dumps(dict(check='timer-diagnostics', status=session.report['status'], setupReason=session.report['setupReason'],
                              rootCause='UNKNOWN')))
        return code
    except (Unsafe, OSError, ValueError, KeyError, TypeError):
        print('{"check":"timer-diagnostics","safe":false,"reason":"REPORT_UNAVAILABLE_OR_UNSAFE"}')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
