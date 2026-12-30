"""Safety and honesty checks for the issue #60 evidence runner. No Swift is run here."""
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import run_timer_diagnostics as runner

HEAD = 'a' * 40
PREPARED = dict(checkoutHead=HEAD, macOS='26.7.3', xcode='26.6', swift='6.3.3')
CANARY = 'synthetic-private-canary'
METHOD = 'retryAndSkipAreMutuallyExclusiveBeforeSuspending'
CONTROL_FILE = ROOT / 'apps/apple/KoeKit/Tests/KoeKitTests/DownloadR1ControlTests.swift'
METHODS, FILES = runner.source_index(ROOT)
INVENTORY = {('KoeKitTests.' + suite, 'example%d()' % n) for n, suite in enumerate(runner.REQUIRED_SUITES)} | {('KoeStoreTests.StoreSuite', 'store()')}


def probe(**changes):
    value = dict(schema=2, settings=dict(seconds=60, held=0, width=3), occupied=0, rounds=9, timeouts=0, unreported=0, slowestMs=12,
        executor=dict(submitted=9, started=9, over1s=0, over5s=0, maxDelayMs=4, maxChildren=2),
        retained=[dict(round=1, timedOut=False, reportedLater=False, failureCount=1, onlyStalled=True, attempts=1, droppedEvents=0,
                       milliseconds=dict(sleepEntered=1, clockRead=2, reportObserved=3))])
    value.update(changes)
    return value


def controls():
    return [dict(schema=1, firstRetries=flag, step=step, error='none')
            for flag in (True, False) for step in ('firstReportSeen', 'verifierHeld', 'operationFinished')]


def original(**changes):
    """One healthy wait of the original method."""
    value = dict(schema=1, outcome='passed', stage='reportPublished', priority=25, polls=3, droppedEvents=0, maxChildren=2,
        milliseconds=dict(waitStarted=1, waitEnded=9, lastPoll=8, sleeping=1, awakened=2, deadlineRead=3, failureRecorded=4,
                          cleanupEntered=5, cleanupReturned=6, reportPublished=7), canaries=[dict(submitted=0, started=1)])
    return dict(value, **changes)


def lines(prefix, values):
    return ''.join('\n' + prefix + ' ' + (v if isinstance(v, str) else json.dumps(v)) + '\n' for v in values)


def output(probes=None, taps=None, issues=(), products=1, failed=False, originals=None):
    count = len(INVENTORY)
    text = lines('KOE_TIMER_DIAGNOSTIC', [probe()] if probes is None else probes)
    text += lines('KOE_TIMER_CONTROL', controls() if taps is None else taps)
    text += lines('KOE_TIMER_ORIGINAL', [original()] if originals is None else originals)
    body = '◇ Test run started.\n' + text + ''.join(line + '\n' for line in issues)
    end = ('✘ Test run with %d tests in 5 suites failed after 1.0 seconds with %d issues.\n' % (count, len(issues)) if failed
           else '✔ Test run with %d tests in 5 suites passed after 1.0 seconds.\n' % count)
    return body + end + ('◇ Test run started.\n✔ Test run with 1 test in 1 suite passed after 1.0 seconds.\n' if products == 2 else '')


def xml(names=None, failing=()):
    names = sorted(INVENTORY) if names is None else names
    cases = ''.join('<testcase classname="%s" name="%s">%s</testcase>' % (c, n, '<failure/>' if n in failing else '') for c, n in names)
    return '<testsuites><testsuite tests="%d" failures="%d">%s</testsuite></testsuites>' % (len(names), len(failing), cases)


class RoundCase(unittest.TestCase):
    def read(self, stdout=None, *, exit_code=0, report=None, stderr=b'', reason='NONE', summary=None, cleanup=None):
        stdout = output() if stdout is None else stdout
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp).resolve()
            (directory / 'stdout').write_bytes(stdout if isinstance(stdout, bytes) else stdout.encode())
            (directory / 'stderr').write_bytes(stderr)
            (directory / 'xunit').mkdir()
            (directory / 'xunit/execution.xml').write_text(xml() if report is None else report)
            row = runner.blank_round(1)
            row.update(started=True, exitCode=exit_code, reason=reason, processesToClean=0, processesSurviving=0, cleanupVerified=True)
            row.update(cleanup or {})
            empty = dict(available=False, truncated=False, records=[])
            runner.read_round(row, ROOT, directory, directory / 'xunit', HEAD, INVENTORY, METHODS, FILES,
                              summarise=lambda *_: summary or empty)
        self.document(row)  # everything a round can produce must satisfy the closed schema
        self.assertNotIn(CANARY, json.dumps(row))
        return row

    def document(self, *rows, status='RUNNING'):
        report = dict(schema=3, issue=60, environment='local', rootCause='UNKNOWN', status=status, setupReason='NONE',
            checkoutHead=HEAD, sourceHead=None, macOS='26.7.3', xcode='26.6', swift='6.3.3', buildSystem='default',
            plannedRounds=3, probeSeconds=60, prepareSteps=7, prepareStepsCleaned=7, prepareProcessesToClean=2, inventory=len(INVENTORY),
            rounds=[*rows, *(runner.blank_round(n + 1) for n in range(len(rows), 3))])
        runner.check_report(report, METHODS, FILES)
        return report


class RoundTests(RoundCase):
    def test_complete_round_passes(self):
        row = self.read()
        self.assertTrue(row['passed'], row)
        self.assertEqual((row['products'], row['executed'], row['reason']), (1, len(INVENTORY), 'NONE'))

    def test_two_products_never_pass(self):
        row = self.read(output(products=2))
        self.assertEqual(row['products'], 2)
        self.assertFalse(row['passed'])
        self.assertEqual(row['reason'], 'NOT_VERIFIED')

    def test_missing_or_unexpected_method_never_passes(self):
        names = sorted(INVENTORY)
        for changed in (names[1:], names[1:] + [('KoeKitTests.Other', 'other()')], names + [names[0]], []):
            with self.subTest(count=len(changed)):
                self.assertFalse(self.read(report=xml(changed))['passed'])

    def test_missing_duplicate_or_damaged_evidence_never_passes(self):
        cut = json.dumps(probe())[:-9]
        for probes, state in (([], 'MISSING'), ([probe(), probe()], 'DUPLICATE'), ([cut], 'INVALID'), ([cut + 'warning: x'], 'INVALID')):
            with self.subTest(state=state):
                row = self.read(output(probes=probes))
                self.assertEqual(row['probeState'], state)
                self.assertIsNone(row['probe'])
                self.assertFalse(row['passed'])
        self.assertFalse(self.read(output(taps=controls()[1:]))['passed'])
        self.assertFalse(self.read(output(taps=[]))['passed'])

    def test_exit_status_alone_cannot_pass_or_hide_a_failure(self):
        self.assertFalse(self.read(exit_code=1)['passed'])
        self.assertFalse(self.read(output(failed=True), exit_code=0)['passed'])
        self.assertFalse(self.read(output(probes=[probe(timeouts=1)]))['passed'])
        self.assertFalse(self.read(reason='DEADLINE', exit_code=None)['passed'])

    def test_oversized_output_never_passes(self):
        row = self.read(stderr=b'x\n' * (600 * 1024))
        self.assertTrue(row['outputTruncated'])
        self.assertFalse(row['passed'])

    def test_invalid_utf8_never_passes_or_escapes(self):
        row = self.read(output().encode() + b'\xff' + CANARY.encode())
        self.assertFalse(row['passed'])
        self.assertFalse(self.read(output().encode().replace(b'"slowestMs": 12', b'"slowestMs": "\xff"'))['passed'])


class HeadBindingTests(RoundCase):
    SOURCE = 'd' * 40
    OTHER = 'b' * 40

    def passed(self, **changes):
        value = self.document(*(dict(self.read(), round=n) for n in (1, 2, 3)), status='ALL_ROUNDS_PASSED')
        return dict(value, **dict(dict(sourceHead=self.SOURCE), **changes))

    def started(self, **changes):
        value = self.document(dict(self.read(output(failed=True), exit_code=1)))
        return dict(value, **dict(dict(sourceHead=self.SOURCE, status='ROUND_FAILED'), **changes))

    def setup_failed(self, reason, **changes):
        value = self.document()
        value.update(status='SETUP_FAILED', setupReason=reason, checkoutHead=None, sourceHead=self.SOURCE, macOS=None, xcode=None, swift=None,
                     prepareSteps=0, prepareStepsCleaned=0, prepareProcessesToClean=0, inventory=0)
        return dict(value, **changes)

    def cli(self, value, *flags):
        """The real command, as the workflow calls it. Returns its exit code."""
        with tempfile.TemporaryDirectory() as temp, contextlib.chdir(ROOT), contextlib.redirect_stdout(io.StringIO()) as out, \
                contextlib.redirect_stderr(io.StringIO()):
            (Path(temp) / runner.REPORT_NAME).write_text(json.dumps(value, sort_keys=True, indent=1) + '\n')
            code = runner.main(['validate', '--output', temp, *(flags or ('--expected-head', HEAD, '--source-head', self.SOURCE))])
        self.assertEqual('"safe": true' in out.getvalue(), code == 0)
        return code

    def rejected(self, value):
        with self.assertRaises(runner.Unsafe):
            runner.check_report(value, METHODS, FILES)
        with tempfile.TemporaryDirectory() as temp:
            (Path(temp) / runner.REPORT_NAME).write_text(json.dumps(value, sort_keys=True, indent=1) + '\n')
            with self.assertRaises(runner.Unsafe):
                runner.validate(ROOT, Path(temp))
        self.assertEqual(self.cli(value), 1)

    def test_matching_reports_are_accepted(self):
        self.assertEqual(self.cli(self.passed()), 0)
        self.assertEqual(self.cli(self.started()), 0)

    def test_report_of_another_checkout_or_source_is_rejected(self):
        for name, value in (('passed', self.passed()), ('started', self.started())):
            for change in (dict(checkoutHead=self.OTHER), dict(sourceHead=self.OTHER), dict(sourceHead=None),
                           dict(checkoutHead=self.OTHER, sourceHead='c' * 40)):
                with self.subTest(report=name, change=change):
                    self.assertEqual(self.cli(dict(value, **change)), 1)

    def test_either_flag_is_checked_alone(self):
        value = self.passed(checkoutHead=self.OTHER)
        self.assertEqual(self.cli(value, '--expected-head', HEAD), 1)
        self.assertEqual(self.cli(value, '--source-head', self.SOURCE), 0)
        self.assertEqual(self.cli(value, '--source-head', self.OTHER), 1)

    def test_malformed_head_is_a_usage_error(self):
        for bad in ('', 'a' * 39, 'A' * 40, HEAD + '\n', 'refs/heads/master'):
            for flag in ('--expected-head', '--source-head'):
                with self.assertRaises(SystemExit) as stopped:
                    self.cli(self.passed(), flag, bad)
                self.assertEqual(stopped.exception.code, 2)

    def test_early_setup_failure_without_a_checkout_is_kept(self):
        for reason in ('PLATFORM', 'CHECKOUT', 'INTERNAL', 'INTERRUPTED'):
            with self.subTest(reason=reason):
                self.assertEqual(self.cli(self.setup_failed(reason)), 0)

    def test_only_a_checkout_failure_may_show_another_checkout(self):
        self.assertEqual(self.cli(self.setup_failed('CHECKOUT', checkoutHead=self.OTHER)), 0)
        for reason in ('PLATFORM', 'INTERNAL', 'INTERRUPTED', 'KOEKIT_BUILD'):
            with self.subTest(reason=reason):
                self.assertEqual(self.cli(self.setup_failed(reason, checkoutHead=self.OTHER)), 1)

    def test_later_setup_failure_must_be_bound(self):
        for reason in ('LOCKS', 'RESOLVE', 'KOEKIT_BUILD', 'INVENTORY', 'CLEANUP_UNVERIFIED'):
            with self.subTest(reason=reason):
                self.assertEqual(self.cli(self.setup_failed(reason)), 1)
                self.assertEqual(self.cli(self.setup_failed(reason, checkoutHead=HEAD)), 0)
        self.assertEqual(self.cli(self.setup_failed('INTERNAL', prepareSteps=1, prepareStepsCleaned=1)), 1)
        self.assertEqual(self.cli(self.document() | dict(sourceHead=self.SOURCE, checkoutHead=None)), 1)

    def test_setup_failure_must_still_name_the_right_source(self):
        for reason in ('PLATFORM', 'CHECKOUT', 'KOEKIT_BUILD'):
            self.assertEqual(self.cli(self.setup_failed(reason, checkoutHead=HEAD, sourceHead=self.OTHER)), 1)

    def test_executed_reports_need_real_preparation_facts(self):
        for name, build in (('passed', self.passed), ('started', self.started)):
            for change in (dict(checkoutHead=None), dict(macOS=None), dict(xcode=None), dict(swift=None), dict(inventory=0),
                           dict(prepareSteps=0, prepareStepsCleaned=0, prepareProcessesToClean=0)):
                with self.subTest(report=name, change=change):
                    self.rejected(build(**change))

    def test_executed_count_must_agree_with_the_inventory(self):
        for build in (self.passed, self.started):
            self.rejected(build(inventory=len(INVENTORY) + 1))
        value = self.passed()
        value['rounds'][1]['executed'] -= 1
        self.rejected(value)
        partial = self.document(self.read(report=xml(sorted(INVENTORY)[1:])))  # a truthful mismatch stays reportable
        self.assertEqual(self.cli(dict(partial, status='EVIDENCE_INCOMPLETE', sourceHead=self.SOURCE)), 0)

    def test_failure_labels_cannot_excuse_executed_rounds(self):
        for reason in ('CHECKOUT', 'PLATFORM', 'KOEKIT_BUILD'):
            with self.subTest(reason=reason):
                self.rejected(self.started(status='SETUP_FAILED', setupReason=reason))
        self.assertEqual(self.cli(self.setup_failed('NONE')), 1)
        self.rejected(self.setup_failed('CHECKOUT', status='ALL_ROUNDS_PASSED'))
        self.assertEqual(self.cli(self.started(status='SETUP_FAILED', setupReason='INTERRUPTED')), 0)


class CleanupReportTests(RoundCase):
    CASES = ((dict(processesToClean=1), 'PROCESSES_LEFT_RUNNING'), (dict(processesSurviving=1, cleanupVerified=False), 'CLEANUP_UNVERIFIED'),
             (dict(processesToClean=None, processesSurviving=None, cleanupVerified=False), 'CLEANUP_UNVERIFIED'))

    def test_each_cleanup_problem_has_its_own_record_and_fails(self):
        for change, reason in self.CASES:
            row = self.read(cleanup=change)
            self.assertEqual((row['passed'], row['reason']), (False, reason))
        self.assertEqual(self.read(output(failed=True), exit_code=1, cleanup=self.CASES[1][0])['reason'], 'TESTS_FAILED')
        self.assertEqual(self.read(exit_code=None, reason='DEADLINE', cleanup=self.CASES[2][0])['reason'], 'DEADLINE')

    def test_no_edited_report_can_claim_all_rounds_passed(self):
        good = self.document(*(dict(self.read(), round=n) for n in (1, 2, 3)), status='ALL_ROUNDS_PASSED')
        edits = [lambda v, c=change: v['rounds'][2].update(c) for change, _ in self.CASES]
        edits += [lambda v: v.update(prepareStepsCleaned=6), lambda v: v['rounds'][2].update(processesSurviving=1),
                  lambda v: v['rounds'][2].update(processesSurviving=None), lambda v: v['rounds'][2].pop('cleanupVerified')]
        for edit in edits:
            for claim in (True, False):
                value = copy.deepcopy(good)
                edit(value)
                value['rounds'][2]['passed'] = claim
                with self.assertRaises(runner.Unsafe):
                    runner.check_report(value, METHODS, FILES)
                with tempfile.TemporaryDirectory() as temp:
                    (Path(temp) / runner.REPORT_NAME).write_text(json.dumps(value, sort_keys=True, indent=1) + '\n')
                    with self.assertRaises(runner.Unsafe):
                        runner.validate(ROOT, Path(temp))

    def test_nothing_may_start_after_an_unverified_cleanup(self):
        bad = self.read(cleanup=self.CASES[1][0])
        self.document(bad)
        with self.assertRaises(runner.Unsafe):
            self.document(bad, dict(self.read(), round=2))


class IssueTests(RoundCase):
    def issue(self, detail, *, arguments=' with 1 argument firstRetries → true', line=50, file='DownloadR1ControlTests.swift', method=METHOD):
        return '✘ Test %s(firstRetries:) recorded an issue%s at %s:%d:6: %s' % (method, arguments, file, line, detail)

    def test_parameterised_timeout_is_told_apart_from_an_assertion(self):
        rows = [self.issue('Caught error: DownloadTestTimeout()'), self.issue('Expectation failed: ' + CANARY, line=74),
                self.issue('Caught error: ' + CANARY), self.issue('Issue recorded', line=72),
                self.issue('Caught error: DownloadTestTimeout()', arguments='')]
        row = self.read(output(issues=rows, failed=True), exit_code=1)
        self.assertEqual([(i['kind'], i['caught'], i['parameterised']) for i in row['issues']],
            [('caughtError', 'DownloadTestTimeout', True), ('expectation', 'NONE', True), ('caughtError', 'OTHER', True),
             ('recorded', 'NONE', True), ('caughtError', 'DownloadTestTimeout', False)])
        self.assertTrue(row['issuesComplete'])
        self.assertEqual(row['reason'], 'TESTS_FAILED')

    def test_unknown_names_and_locations_are_counted_not_copied(self):
        rows = [self.issue('Issue recorded', method='x' + CANARY.replace('-', '')), self.issue('Issue recorded', file='Unknown.swift'),
                self.issue('Issue recorded', line=99999), '✘ Test "' + CANARY + '" recorded an issue at /private/' + CANARY + '.swift:1:1: x']
        row = self.read(output(issues=rows, failed=True), exit_code=1)
        self.assertEqual((row['issues'], row['issuesUnparsed'], row['issuesComplete']), ([], 4, False))

    def test_a_lost_issue_line_is_reported_as_incomplete(self):
        text = output(issues=[self.issue('Issue recorded')], failed=True).replace('with 1 issues', 'with 7 issues')
        row = self.read(text, exit_code=1)
        self.assertEqual(row['issuesReported'], 7)
        self.assertFalse(row['issuesComplete'])

    def test_shared_summary_keeps_only_closed_names(self):
        value = dict(schema=1, checkout_head=HEAD, status='available', reason='OK', truncated=True, failures=[dict(check='koekit-tests', records=[
            dict(reason='SWIFT_ISSUE', test_id=METHOD, issue_kind='unknown', source=dict(basename=CANARY, line=1)),
            dict(reason='SWIFT_ISSUE', test_id=CANARY, issue_kind=CANARY, exception=CANARY), dict(reason=CANARY)])])
        done = subprocess.CompletedProcess([], 0, stdout=json.dumps(value).encode())
        out = runner.read_summary(ROOT, Path('unused'), HEAD, 1, METHODS, run=lambda *a, **k: done)
        self.assertTrue(out['truncated'])
        self.assertEqual(out['records'], [dict(reason='SWIFT_ISSUE', method=METHOD, kind='unknown'), dict(reason='SWIFT_ISSUE')])
        self.assertFalse(runner.read_summary(ROOT, Path('unused'), HEAD, 1, METHODS,
            run=lambda *a, **k: subprocess.CompletedProcess([], 1, stdout=CANARY.encode()))['available'])


class SchemaTests(RoundCase):
    def test_probe_rejects_everything_outside_the_schema(self):
        def nested(path, value):
            out = copy.deepcopy(probe())
            target = out
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            return out
        bad = [nested(['path'], '/private/' + CANARY), nested(['settings', 'argv'], CANARY), nested(['executor', 'id'], CANARY),
               nested(['retained', 0, 'title'], CANARY), nested(['retained', 0, 'stageAtWatchdog'], CANARY),
               nested(['retained', 0, 'milliseconds', CANARY], 1), nested(['rounds'], '9'), nested(['rounds'], True), nested(['rounds'], 1.5),
               nested(['timeouts'], -1), nested(['timeouts'], 10 ** 12), nested(['schema'], 1), nested(['settings', 'held'], 1),
               nested(['settings', 'seconds'], 30), nested(['occupied'], 1), nested(['retained'], probe()['retained'] * 33)]
        missing = probe()
        del missing['timeouts']
        for value in [*bad, missing, '[]', 'null', '{"schema":2,"schema":2}', 'NaN', '[' * 5000]:
            with self.subTest(kind=str(value)[:30]):
                row = self.read(output(probes=[value]))
                self.assertEqual((row['probeState'], row['probe']), ('INVALID', None))

    def test_control_line_rejects_unknown_content(self):
        for change in (dict(step=CANARY), dict(error=CANARY), dict(extra=CANARY), dict(firstRetries=1), dict(schema=2)):
            row = self.read(output(taps=[dict(controls()[0], **change), *controls()[1:]]))
            self.assertEqual((row['controlState'], row['control']), ('INVALID', []))
        self.assertFalse(self.read(output(taps=[*controls(), dict(controls()[0], step='operationThrew', error='busy')]))['passed'])

    def test_marker_inside_other_output_invalidates_the_evidence(self):
        for extra in ('x KOE_TIMER_DIAGNOSTIC {}\n', 'KOE_TIMER_DIAGNOSTIC{}\n', 'KOE_TIMER_DIAGNOSTIC {} KOE_TIMER_DIAGNOSTIC {}\n'):
            self.assertEqual(self.read(extra + output())['probeState'], 'INVALID')

    def test_report_rejects_injected_content_and_false_passes(self):
        good = self.document(self.read())
        for path, value in ((['note'], CANARY), (['rootCause'], 'FIXED'), (['macOS'], CANARY), (['checkoutHead'], CANARY),
                            (['rounds', 0, 'failedMethods'], [CANARY]), (['rounds', 0, 'failedMethods'], ['notAMethodHere']),
                            (['rounds', 0, 'reason'], CANARY), (['rounds', 0, 'probe', 'path'], CANARY), (['rounds', 1, 'passed'], True),
                            (['status'], 'ALL_ROUNDS_PASSED'), (['plannedRounds'], 1), (['rounds'], good['rounds'][:2]),
                            (['rounds'], [good['rounds'][0]] * 3)):
            changed = copy.deepcopy(good)
            target = changed
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            with self.subTest(path=path), self.assertRaises(runner.Unsafe):
                runner.check_report(changed, METHODS, FILES)

    def test_upload_gate_accepts_only_the_canonical_report(self):
        data = runner.check_report(self.document(self.read()), METHODS, FILES)
        for name, content, extra, accepted in ((runner.REPORT_NAME, data, None, True), (runner.REPORT_NAME, data, 'raw.log', False),
                (runner.REPORT_NAME, data + CANARY.encode(), None, False), (runner.REPORT_NAME, data.replace(b'\n', b' \n', 1), None, False),
                (runner.REPORT_NAME, data.replace(b'UNKNOWN', b'\xff\xffKNOWN'), None, False), ('other.json', data, None, False)):
            with tempfile.TemporaryDirectory() as temp:
                (Path(temp) / name).write_bytes(content)
                if extra:
                    (Path(temp) / extra).write_text(CANARY)
                if accepted:
                    runner.validate(ROOT, Path(temp))
                else:
                    with self.assertRaises(runner.Unsafe):
                        runner.validate(ROOT, Path(temp))
        with tempfile.TemporaryDirectory() as temp:
            (Path(temp) / runner.REPORT_NAME).symlink_to(CONTROL_FILE)
            with self.assertRaises(runner.Unsafe):
                runner.validate(ROOT, Path(temp))


class OriginalWaitTests(RoundCase):
    def failed(self, canaries, **changes):
        times = dict(waitStarted=1000, waitEnded=6000, lastPoll=5999)
        return original(**dict(dict(outcome='watchdog', stage='timerNotAtClock', reportedLater=True, milliseconds=times, canaries=canaries), **changes))

    def every(self, step, delay, start=900, end=6000):
        return [dict(submitted=at, started=at + delay) for at in range(start, end, step)]

    def test_original_evidence_is_required_once_and_must_have_passed(self):
        for values, state in (([], 'MISSING'), ([original()] * 2, 'DUPLICATE'), ([original(path=CANARY)], 'INVALID'),
                              ([original(stage=CANARY)], 'INVALID'), ([original(canaries=[dict(submitted=1, id=CANARY)])], 'INVALID'),
                              ([original(canaries=[dict(submitted=1)] * 257)], 'INVALID'), ([self.failed(self.every(100, 1))], 'OK')):
            with self.subTest(state=state, count=len(values)):
                row = self.read(output(originals=values))
                self.assertEqual((row['originalState'], row['passed']), (state, False))

    def test_executor_view_has_fixed_limits(self):
        stalled = [dict(submitted=at) for at in range(900, 6000, 180)]
        released = [dict(submitted=at, started=5990) for at in range(900, 6000, 180)]
        for name, canaries, changes, view in (
                ('never started', stalled, {}, 'POOL_WIDE_DELAY'), ('released at the end', released, {}, 'POOL_WIDE_DELAY'),
                ('many medium delays', self.every(180, 1200), {}, 'POOL_WIDE_DELAY'),
                ('fast', self.every(180, 20), {}, 'POOL_RESPONSIVE'), ('587 ms', self.every(180, 587), {}, 'UNRESOLVED'),
                ('one short stall', self.every(180, 20) + [dict(submitted=2000, started=4000)], {}, 'UNRESOLVED'),
                ('starts after the wait', self.every(180, 20, start=6001, end=7000), {}, 'UNRESOLVED'),
                ('covers only the end', self.every(180, 20, start=4000), {}, 'UNRESOLVED'),
                ('none', [], {}, 'UNRESOLVED'), ('events lost', stalled, dict(droppedEvents=1), 'UNRESOLVED'),
                ('passed', stalled, dict(outcome='passed'), 'NOT_APPLICABLE'), ('other error', stalled, dict(outcome='otherError'), 'NOT_APPLICABLE')):
            with self.subTest(name=name):
                self.assertEqual(self.read(output(originals=[self.failed(canaries, **changes)], failed=True), exit_code=1)['executorView'], view)

    def test_stored_view_is_recomputed(self):
        value = self.document(self.read(output(originals=[self.failed(self.every(180, 20))], failed=True), exit_code=1))
        value['rounds'][0]['executorView'] = 'POOL_WIDE_DELAY'
        with self.assertRaises(runner.Unsafe):
            runner.check_report(value, METHODS, FILES)


class SessionTests(RoundCase):
    def session(self, results, *, setup=None):
        """Drives the real run loop; only preparation and Swift are replaced."""
        calls = []

        def prepare(session):
            if setup:
                raise runner.SetupFailure(setup)
            session.report.update(PREPARED, prepareSteps=7, prepareStepsCleaned=7, inventory=len(INVENTORY))

        def one(session, row):
            calls.append(row['round'])
            row.update(dict(copy.deepcopy(results[len(calls) - 1]), round=row['round']))
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(runner.Session, 'prepare', prepare), \
                mock.patch.object(runner.Session, 'round', one), contextlib.redirect_stdout(io.StringIO()):
            output_folder = Path(temp) / 'safe'
            output_folder.mkdir()
            code = runner.Session(ROOT, output_folder, target=False, expected_head=None, source_head=None).run()
            value = runner.validate(ROOT, output_folder)
        return code, calls, value

    def test_every_round_runs_and_one_failure_fails_the_command(self):
        good, bad = self.read(), self.read(output(failed=True), exit_code=1)
        for results in ([bad, good, good], [good, bad, good], [good, good, bad]):
            code, calls, value = self.session(results)
            self.assertEqual((code, calls, value['status']), (1, [1, 2, 3], 'ROUND_FAILED'))

    def test_missing_evidence_fails_without_being_called_a_test_failure(self):
        code, _, value = self.session([self.read(), self.read(output(probes=[])), self.read()])
        self.assertEqual((code, value['status']), (1, 'EVIDENCE_INCOMPLETE'))

    def test_all_passing_is_still_not_a_diagnosis(self):
        code, _, value = self.session([self.read()] * 3)
        self.assertEqual((code, value['status'], value['rootCause']), (0, 'ALL_ROUNDS_PASSED', 'UNKNOWN'))

    def test_setup_failure_stops_and_keeps_the_unrun_reason(self):
        code, calls, value = self.session([], setup='KOEKIT_BUILD')
        self.assertEqual((code, calls, value['status'], value['setupReason']), (78, [], 'SETUP_FAILED', 'KOEKIT_BUILD'))
        self.assertEqual([row['reason'] for row in value['rounds']], ['NOT_RUN'] * 3)

    def test_interrupted_run_keeps_earlier_rounds(self):
        stopped = dict(runner.blank_round(2), started=True, reason='INTERRUPTED', processesToClean=1, processesSurviving=0, cleanupVerified=True)
        code, calls, value = self.session([self.read(), stopped])
        self.assertEqual((code, calls, value['status']), (1, [1, 2], 'EVIDENCE_INCOMPLETE'))
        self.assertTrue(value['rounds'][0]['passed'])

    def test_output_folder_is_never_reused(self):
        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner.main(['run', '--output', temp]), 1)
            self.assertEqual(os.listdir(temp), [])


class ProcessTests(unittest.TestCase):
    def execute(self, source, **options):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        directory = Path(temporary.name)
        result = runner.execute([sys.executable, '-c', source], cwd=directory, env=dict(PATH=os.environ['PATH']), directory=directory,
                                **dict(dict(deadline=20), **options))
        return result, directory

    def test_exit_status_and_streams_are_kept_apart(self):
        (code, reason, _, cleanup), directory = self.execute('import sys;print("a");print("b",file=sys.stderr);sys.exit(3)')
        self.assertEqual((code, reason, cleanup), (3, 'NONE', (0, 0, True)))
        self.assertEqual(((directory / 'stdout').read_text(), (directory / 'stderr').read_text()), ('a\n', 'b\n'))

    def test_deadline_ends_grandchildren_in_other_process_groups_only(self):
        bystander = subprocess.Popen([sys.executable, '-c', 'import time;time.sleep(60)'], start_new_session=True)
        self.addCleanup(lambda: (bystander.kill(), bystander.wait()))
        child = ('import subprocess,sys,time,os;p=subprocess.Popen([sys.executable,"-c","import signal,time;'
                 'signal.signal(signal.SIGTERM,signal.SIG_IGN);print(1,flush=True);time.sleep(60)"],stdout=subprocess.PIPE,preexec_fn=lambda:os.setpgid(0,0));'
                 'p.stdout.readline();print(p.pid,flush=True);time.sleep(60)')
        (code, reason, _, cleanup), directory = self.execute(child, deadline=2)
        self.assertEqual((code, reason, cleanup), (None, 'DEADLINE', (1, 0, True)))
        grandchild = int((directory / 'stdout').read_text())
        for _ in range(50):
            state = subprocess.run(['ps', '-o', 'stat=', '-p', str(grandchild)], capture_output=True, text=True).stdout.strip()
            if not state or state.startswith('Z'):
                break
            time.sleep(0.1)
        self.assertTrue(not state or state.startswith('Z'), 'grandchild survived')
        self.assertIsNone(bystander.poll())

    def test_output_is_bounded(self):
        (_, reason, _, cleanup), _ = self.execute('import time\nwhile True: print("x"*4096,flush=True)', limit=64 * 1024)
        self.assertEqual((reason, cleanup.verified), ('OUTPUT_LIMIT', True))

    def test_interrupt_is_recorded_after_cleanup(self):
        with mock.patch.object(runner.time, 'sleep', side_effect=[KeyboardInterrupt] + [None] * 100):
            (code, reason, _, cleanup), _ = self.execute('import time;time.sleep(60)')
        self.assertEqual((code, reason), (None, 'INTERRUPTED'))
        self.assertIsInstance(cleanup.verified, bool)

    def test_unverified_cleanup_never_replaces_the_original_outcome(self):
        with mock.patch.object(runner, 'process_table', side_effect=runner.ProcessListUnavailable):
            for source, options, expected in (('raise SystemExit(3)', {}, (3, 'NONE')), ('import time;time.sleep(60)', dict(deadline=0.5), (None, 'DEADLINE')),
                                              ('import time\nwhile True: print("x"*4096,flush=True)', dict(limit=64 * 1024), (None, 'OUTPUT_LIMIT'))):
                outcome, _ = self.execute(source, **options)
                self.assertEqual((outcome.code, outcome.reason), expected)
                self.assertEqual(outcome.cleanup, (None, None, False))

    def test_descendant_in_another_session_is_ended_with_its_parent(self):
        child = ('import subprocess,sys,time;p=subprocess.Popen([sys.executable,"-c","import time;time.sleep(60)"],start_new_session=True);'
                 'print(p.pid,flush=True);time.sleep(60)')
        outcome, directory = self.execute(child, deadline=2)
        self.assertEqual(outcome.cleanup, (1, 0, True))
        state = subprocess.run(['ps', '-o', 'stat=', '-p', (directory / 'stdout').read_text().strip()], capture_output=True, text=True).stdout
        self.assertTrue(not state.strip() or state.strip().startswith('Z'))

    def test_reused_leader_number_is_unknown_and_never_signalled(self):
        process = mock.Mock(pid=424242, returncode=0)
        process.poll.return_value = 0
        table = {os.getpid(): (1, 'self'), 424242: (1, 'someone else')}
        with mock.patch.object(runner, 'process_table', return_value=table), mock.patch.object(runner.os, 'kill') as kill:
            self.assertEqual(runner.stop_session(process), (None, None, False))
        kill.assert_not_called()
        process.kill.assert_not_called()


class CleanupGateTests(RoundCase):
    """Real child processes behind the real step/round/run code; only Swift is replaced."""
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        (self.root / 'safe').mkdir()
        (self.root / 'scratch').mkdir()
        self.children = self.root / 'children'
        self.children.write_text('')
        self.addCleanup(self.end_children)
        suite = self.root / 'suite.py'
        suite.write_text(
            'import os,subprocess,sys\n'
            'if sys.argv[1] == "leave":\n'
            '    p = subprocess.Popen([sys.executable, "-c", "import time;print(1,flush=True);time.sleep(40)"], stdout=subprocess.PIPE,\n'
            '                         stderr=subprocess.DEVNULL, preexec_fn=lambda: os.setpgid(0, 0))\n'
            '    p.stdout.readline()\n'
            '    open(%r, "a").write(str(p.pid) + "\\n")\n'
            'if sys.argv[-2] == "--xunit-output": open(sys.argv[-1], "w").write(%r)\n'
            'sys.stdout.reconfigure(encoding="utf-8"); print(%r)\n'
            'sys.stdout.flush(); os._exit(int(sys.argv[2]))\n' % (str(self.children), xml(), output()))
        self.suite = str(suite)

    def end_children(self):
        for pid in self.children.read_text().split():
            with contextlib.suppress(ProcessLookupError):
                os.kill(int(pid), 9)

    def broken_ps(self, body):
        folder = self.root / 'bin'
        folder.mkdir(exist_ok=True)
        (folder / 'ps').write_text('#!/bin/sh\n' + body + '\n')
        (folder / 'ps').chmod(0o700)
        return mock.patch.dict(os.environ, PATH=str(folder) + ':' + os.environ['PATH'])

    def session(self, mode='clean', code=0):
        made = runner.Session(ROOT, self.root / 'safe', target=False, expected_head=None, source_head=None)
        made.scratch, made.env, made.inventory = self.root / 'scratch', dict(PATH=os.environ['PATH']), INVENTORY
        made.report.update(PREPARED, inventory=len(INVENTORY))
        made.test = [sys.executable, self.suite, mode, str(code)]
        return made

    def run_rounds(self, session):
        def prepare(target):
            target.step('KOEKIT_BUILD', [sys.executable, '-c', ''], target.env)
        with mock.patch.object(runner.Session, 'prepare', prepare), contextlib.redirect_stdout(io.StringIO()):
            code = session.run()
        return code, runner.validate(ROOT, self.root / 'safe')

    def step(self, session, mode='clean', code=0):
        with contextlib.redirect_stdout(io.StringIO()):
            return session.step('KOEKIT_BUILD', [sys.executable, self.suite, mode, str(code)], session.env)

    def test_clean_rounds_still_pass(self):
        code, value = self.run_rounds(self.session())
        self.assertEqual((code, value['status']), (0, 'ALL_ROUNDS_PASSED'))

    def test_child_left_running_by_a_finished_suite_cannot_pass(self):
        code, value = self.run_rounds(self.session('leave'))
        self.assertEqual([row['exitCode'] for row in value['rounds']], [0, 0, 0])
        self.assertEqual([row['passed'] for row in value['rounds']], [False] * 3)
        self.assertEqual([(r['processesToClean'], r['processesSurviving'], r['cleanupVerified'], r['reason']) for r in value['rounds']],
                         [(1, 0, True, 'PROCESSES_LEFT_RUNNING')] * 3)
        self.assertEqual((code, value['status']), (1, 'EVIDENCE_INCOMPLETE'))

    def test_round_whose_child_survives_stops_the_run(self):
        with mock.patch.object(runner.os, 'kill', lambda *_: None):
            code, value = self.run_rounds(self.session('leave'))
        self.assertEqual([row['started'] for row in value['rounds']], [True, False, False])
        self.assertEqual((code, value['status']), (1, 'EVIDENCE_INCOMPLETE'))

    def test_unavailable_process_list_is_not_zero_processes(self):
        for body in ('exit 1', 'exit 0', 'echo nonsense', 'echo 1'):
            with self.subTest(body=body), self.broken_ps(body), self.assertRaises(runner.SetupFailure):
                self.step(self.session())

    def test_round_with_unavailable_process_list_stops_the_run(self):
        session, real = self.session(), runner.Session.round

        def broken(target, row):
            with self.broken_ps('exit 1'):
                real(target, row)
        with mock.patch.object(runner.Session, 'round', broken):
            code, value = self.run_rounds(session)
        self.assertEqual([row['started'] for row in value['rounds']], [True, False, False])
        self.assertEqual((code, value['status']), (1, 'EVIDENCE_INCOMPLETE'))

    def test_preparation_continues_only_after_its_children_are_gone(self):
        self.step(self.session(), 'leave')
        pid = int(self.children.read_text())
        state = subprocess.run(['ps', '-o', 'stat=', '-p', str(pid)], capture_output=True, text=True).stdout.strip()
        self.assertTrue(not state or state.startswith('Z'))
        with mock.patch.object(runner.os, 'kill', lambda *_: None), self.assertRaises(runner.SetupFailure):
            self.step(self.session(), 'leave')


class EnvironmentTests(unittest.TestCase):
    def test_only_the_probe_length_is_added(self):
        dirty = dict(PATH='/usr/bin:/bin', HOME='/' + CANARY, GITHUB_TOKEN=CANARY, KOE_TIMER_DIAGNOSTIC_HOLD='2',
                     KOE_TIMER_DIAGNOSTIC_SECONDS='1', TMPDIR='/' + CANARY, LANG=CANARY)
        with mock.patch.dict(os.environ, dirty, clear=True):
            base = runner.base_environment(Path('/scratch'))
        self.assertEqual(set(base), {'PATH', 'TMPDIR', 'MACOSX_DEPLOYMENT_TARGET', 'CLANG_MODULE_CACHE_PATH', 'SWIFTPM_MODULECACHE_OVERRIDE'})
        self.assertNotIn(CANARY, json.dumps(base))
        added = runner.round_environment(base, Path('/round'))
        self.assertEqual(set(added) - set(base), {'KOE_TIMER_DIAGNOSTIC_SECONDS'})
        self.assertEqual(added['KOE_TIMER_DIAGNOSTIC_SECONDS'], '60')

    def test_build_system_choice(self):
        for swift, expected in (('6.3.3', []), ('6.4.4', ['--build-system', 'native']), ('6.10', ['--build-system', 'native'])):
            self.assertEqual(runner.swift_options(swift), expected)

    def test_inventory_is_strict(self):
        good = b'Build complete!\nKoeKitTests.A/one(x:)\nKoeStoreTests.B/two()\n'
        self.assertEqual(len(runner.read_inventory(good)), 2)
        for bad in (b'KoeKitTests.A/one()\n', good + b'KoeStoreTests.B/two()\n', good + b'KoeKitTests.A/' + CANARY.encode() + b'\n', b''):
            with self.assertRaises(runner.SetupFailure):
                runner.read_inventory(bad)


class SourceTests(unittest.TestCase):
    def test_removing_the_marked_tap_restores_the_original_control(self):
        text = CONTROL_FILE.read_text()
        start, end = text.index('func ' + METHOD), text.index('func switchCannotReorderQueueWhileRetryOwnsVerification')
        self.assertEqual(text.count('CI60-TAP-BEGIN'), text[start:end].count('CI60-TAP-BEGIN'))
        blocks = re.findall(r'(?ms)^        // CI60-TAP-BEGIN\n(.*?)^        // CI60-TAP-END\n|/\*CI60-TAP-BEGIN\*/(.*?)/\*CI60-TAP-END\*/', text)
        self.assertEqual(len(blocks), 4)
        for block in blocks:
            self.assertRegex(''.join(block), r'^ *timerDiagnosticControlTap\(firstRetries, \.[a-zA-Z]+(?:, error)?\)(?:; |\n)$')
        bare = re.sub(r'(?ms)^        // CI60-TAP-BEGIN\n.*?^        // CI60-TAP-END\n|/\*CI60-TAP-BEGIN\*/.*?/\*CI60-TAP-END\*/', '', text)
        self.assertNotIn('CI60', bare)
        import hashlib
        self.assertEqual(hashlib.sha256(bare.encode()).hexdigest(), '28c3dcaa4f5cf219de2113290f15acaba0b43f957b9086cddddc4ebb2338c71f')

    def test_removing_the_marked_taps_restores_the_original_failing_method(self):
        text = (ROOT / 'apps/apple/KoeKit/Tests/KoeKitTests/DownloadProgressTests.swift').read_text()
        start, end = text.index('func inactivityTimerRuns'), text.index('func byteCompletePhase')
        self.assertEqual((text.count('CI60-TAP-BEGIN'), text[start:end].count('CI60-TAP-BEGIN')), (4, 4))
        bare = re.sub(r'(?ms)^        // CI60-TAP-BEGIN\n.*?^        // CI60-TAP-END\n|/\*CI60-TAP-BEGIN\*/.*?/\*CI60-TAP-END\*/', '', text)
        import hashlib
        self.assertEqual(hashlib.sha256(bare.encode()).hexdigest(), '751548bc2c0201b9e1d5042f983e33ddd8c7a1cb385780932b479644ea821357')

    def test_workflow_cannot_hide_a_failure_or_publish_raw_output(self):
        workflow = json.loads((ROOT / '.github/workflows/koe-timer-diagnostics.yml').read_text())
        self.assertEqual(workflow['permissions'], {'contents': 'read'})
        self.assertEqual(set(workflow['on']), {'pull_request', 'workflow_dispatch'})
        self.assertNotIn('secrets', json.dumps(workflow))
        job, = workflow['jobs'].values()
        self.assertEqual(job['runs-on'], 'macos-26')
        self.assertNotIn('permissions', job)
        steps = job['steps']
        for step in [job, *steps]:
            self.assertNotIn('continue-on-error', step)
            self.assertNotIn('||', step.get('run', ''))
        self.assertIs(steps[0]['with']['persist-credentials'], False)
        uploads = [s for s in steps if 'upload-artifact' in s.get('uses', '')]
        self.assertEqual([s['with']['path'] for s in uploads], ['.koe-evidence/ci60-safe/' + runner.REPORT_NAME])
        self.assertIn("steps.safe.outcome == 'success'", uploads[0]['if'])
        self.assertEqual([s.get('id') for s in steps if 'if' in s], ['safe', None])
        collect = next(s for s in steps if ' run --output' in s.get('run', ''))
        self.assertNotIn('--local', collect['run'])
        safe = next(s for s in steps if s.get('id') == 'safe')
        for step in (collect, safe):
            self.assertEqual(step.get('env'), {'SOURCE_HEAD': '${{ github.event.pull_request.head.sha || github.sha }}'})
            self.assertTrue(step['run'].endswith(' --expected-head "$GITHUB_SHA" --source-head "$SOURCE_HEAD"'))
        self.assertNotIn('HOLD', json.dumps(workflow))


if __name__ == '__main__':
    unittest.main()
