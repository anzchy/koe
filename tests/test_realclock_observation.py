"""Actual transport/shell/report entry controls. No Swift/toolchain is launched."""
import copy
import contextlib
import io
import shlex
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / 'tools/ci'), str(ROOT / 'tests')]
import realclock_observation as observation
import run_timer_diagnostics as runner
import ci_attribution as attribution
from test_ci_shared_failure_summary import StandardEntryFixture, HEAD
from test_timer_diagnostics_ci import RoundCase, output, xml, METHODS, FILES, INVENTORY, PREPARED

CANARY = 'SYNTHETIC_RAW_PRIVATE_CANARY'
SOURCE = 'e' * 40


def t(attoseconds):
    return dict(seconds=attoseconds // 10**18, attoseconds=attoseconds % 10**18)


def window(outcome='watchdog'):
    # Serialized protocol fixture, not a fake Clock and not native execution.
    stages = [('clockRead', 0, 0), ('sleepEntered', 1, 50_000_000_000_000_000),
              ('waitStarted', 2, None), ('sleepReturned', 3, 50_000_000_000_000_000),
              ('clockRead', 4, 49_999_999_999_999_999),
              ('waitPassed' if outcome == 'passed' else 'waitFailed', 5_000_000_000_000_000_000, None)]
    return dict(schema=1, suite=observation.SUITE, method=observation.METHOD, outcome=outcome,
                capacity=64, dropped=0, events=[dict(stage=s, real=t(r), logical=None if l is None else t(l)) for s, r, l in stages])


def frame(value=None):
    return observation.PREFIX + json.dumps(window() if value is None else value, separators=(',', ':')).encode() + b'\n'


class RealClockProjectionTests(unittest.TestCase):
    def test_precise_values_survive_without_rounding_or_invented_stage(self):
        value = observation.project(frame(), HEAD, SOURCE)
        self.assertEqual(value['status'], 'available')
        self.assertEqual(value['window']['events'][4]['logical'], t(49_999_999_999_999_999))
        self.assertEqual(value['window'], window())
        self.assertNotIn('failureRecorded', json.dumps(value))

    def test_missing_is_unknown_not_a_timer_or_executor_diagnosis(self):
        value = observation.project(b'ordinary unrelated text', HEAD, SOURCE)
        self.assertEqual((value['status'], value['reason'], value['window']), ('unavailable', 'MISSING', None))

    def test_invalid_fields_counts_durations_names_and_outcomes_fail_closed(self):
        changes = [(['schema'], 2), (['capacity'], True), (['capacity'], 65), (['dropped'], -1), (['dropped'], 1),
                   (['method'], CANARY), (['suite'], 'WrongSuite'), (['outcome'], CANARY),
                   (['events', 0, 'stage'], 'failureRecorded'), (['events', 0, 'real', 'seconds'], True),
                   (['events', 0, 'real', 'seconds'], -1), (['events', 0, 'real', 'attoseconds'], 10**18),
                   (['events', 0, 'real', 'attoseconds'], 0.5), (['events', 1, 'logical'], None)]
        for path, replacement in changes:
            with self.subTest(path=path):
                value = window(); node = value
                for part in path[:-1]: node = node[part]
                node[path[-1]] = replacement
                actual = observation.project(frame(value), HEAD, SOURCE)
                self.assertEqual(actual['status'], 'unavailable')
                self.assertFalse(CANARY in json.dumps(actual))

    def test_duplicates_truncation_missing_unknown_and_raw_injection_are_rejected(self):
        raw = frame()
        missing = window(); del missing['events'][0]['logical']
        injected = window(); injected['command'] = CANARY
        duplicate_key = raw.replace(b'"schema":1', b'"schema":1,"schema":1')
        malformed = [raw + raw, b'forged ' + raw, raw[:-3], raw + b'KOE_REALCLOCK_WINDOW',
                     frame(missing), frame(injected), duplicate_key, b'x' * (observation.MAX_RAW + 1)]
        for raw in malformed:
            with self.subTest(size=len(raw)):
                value = observation.project(raw, HEAD, SOURCE)
                self.assertEqual(value['status'], 'unavailable')
                self.assertIsNone(value['window'])
                self.assertFalse(CANARY in json.dumps(value))

    def test_reordered_and_duplicate_boundary_or_sleep_events_are_rejected(self):
        variants = []
        value = window(); value['events'][1], value['events'][3] = value['events'][3], value['events'][1]; variants.append(value)
        value = window(); value['events'].insert(2, copy.deepcopy(value['events'][2])); variants.append(value)
        value = window(); value['events'].append(copy.deepcopy(value['events'][-1])); variants.append(value)
        value = window(); value['events'][-1]['stage'] = 'waitPassed'; variants.append(value)
        for value in variants:
            self.assertEqual(observation.project(frame(value), HEAD, SOURCE)['status'], 'unavailable')

    def test_bad_heads_are_never_republished(self):
        for head, source in [(CANARY, SOURCE), (HEAD, CANARY), (True, SOURCE), (HEAD, None)]:
            value = observation.project(frame(), head, source)
            self.assertEqual(value['status'], 'unavailable')
            self.assertFalse(CANARY in json.dumps(value))

    def test_no_timer_event_can_be_an_available_but_explicitly_unknown_window(self):
        value = window(); value['events'] = [value['events'][2], value['events'][-1]]
        actual = observation.project(frame(value), HEAD, SOURCE)
        self.assertEqual(actual['status'], 'available')
        self.assertEqual([row['stage'] for row in actual['window']['events']], ['waitStarted', 'waitFailed'])


class RealClockStandardEntryTests(unittest.TestCase):
    def fixture(self, raw=None, *, scenario='summary-only', evidence='regular'):
        fixture = StandardEntryFixture(scenario=scenario, evidence=evidence)
        source = fixture.root / observation.FILE
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_bytes((ROOT / observation.FILE).read_bytes())
        # The old fixture's observer is a CLI executable, not an importable
        # consumer module. This scenario uses the real consumer directly.
        (fixture.ci / 'apple_check_diagnostics.py').write_bytes((ROOT / 'tools/ci/apple_check_diagnostics.py').read_bytes())
        fixture.environment.update(GITHUB_EVENT_NAME='push', GITHUB_SHA=HEAD)
        if raw is not None:
            adapter = fixture.root / 'bin/swift'
            text = adapter.read_text()
            needle = "if args[0]=='test' and shared:\n"
            self.assertEqual(text.count(needle), 1)
            text = text.replace(needle, needle + ' sys.stdout.write(' + repr(raw.decode()) + ')\n')
            adapter.write_text(text)
        return fixture

    def projection(self, run):
        values = [json.loads(line[len(observation.SAFE_PREFIX):]) for line in run['process'].stdout.splitlines()
                  if line.startswith(observation.SAFE_PREFIX)]
        self.assertEqual(len(values), 1)
        observation.validate_envelope(values[0])
        return values[0]

    def test_actual_shell_preserves_failed_window_before_cli_and_cleanup(self):
        with self.fixture(frame()) as fixture:
            run = fixture.run(); value = self.projection(run)
            self.assertEqual(run['process'].returncode, 1)
            self.assertEqual(value['status'], 'available')
            self.assertEqual(value['window'], window())
            self.assertEqual((value['checkoutHead'], value['sourceHead']), (HEAD, HEAD))
            self.assertTrue(any(row[0] == 'test' and 'apps/apple/KoeCLI' in row for row in run['calls']))
            self.assertTrue(any(row['exit_code'] == 7 and row['stage'] == 'test' for row in run['timing']))
            self.assertFalse(CANARY in run['process'].stdout + run['process'].stderr)
            self.assertFalse(list((fixture.root / 'tmp').glob('koe-apple-ci.*')))

    def test_actual_success_path_does_not_publish_a_failure_companion(self):
        with self.fixture(scenario='success') as fixture:
            run = fixture.run()
            self.assertEqual(run['process'].returncode, 0)
            self.assertFalse(observation.SAFE_PREFIX in run['process'].stdout)

    def test_actual_cli_rejects_links_oversize_and_raw_fields_without_replacing_failure(self):
        injected = window(); injected['stderr'] = CANARY
        for evidence, raw, scenario in [('link', frame(), 'summary-only'), ('file', frame(), 'summary-only'),
                                        ('regular', frame(injected), 'summary-only'), ('regular', None, 'oversize')]:
            with self.subTest(evidence=evidence, scenario=scenario), self.fixture(raw, scenario=scenario, evidence=evidence) as fixture:
                run = fixture.run(); value = self.projection(run)
                self.assertEqual(run['process'].returncode, 1)
                self.assertEqual(value['status'], 'unavailable')
                self.assertFalse(CANARY in run['process'].stdout + run['process'].stderr)
                for path, (data, inode) in fixture.sentinels.items():
                    self.assertEqual((path.read_bytes(), path.stat().st_ino), (data, inode))

    def test_actual_cli_binding_failure_stays_safe_and_cli_continues(self):
        with self.fixture(frame()) as fixture:
            fixture.environment['GITHUB_SHA'] = SOURCE
            run = fixture.run(); value = self.projection(run)
            self.assertEqual(value['status'], 'unavailable')
            self.assertEqual(run['process'].returncode, 1)
            self.assertTrue(any(row[0] == 'test' and 'apps/apple/KoeCLI' in row for row in run['calls']))

    def test_pr_binding_uses_actual_checkout_parent_and_rejects_foreign_checkout(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.dict(os.environ, {'GITHUB_EVENT_NAME':'pull_request', 'GITHUB_SHA':HEAD}, clear=True):
            def result(argv, **kwargs):
                value = HEAD if 'rev-parse' in argv else 'b'*40 + ' ' + SOURCE
                return subprocess.CompletedProcess(argv, 0, (value + '\n').encode(), b'')
            actual_popen = subprocess.Popen
            def raw_commit(argv, **kwargs):
                header = ('tree ' + 'c'*40 + '\nparent ' + 'b'*40 + '\nparent ' + SOURCE +
                          '\nauthor Synthetic <synthetic@example.invalid> 1 +0000\n' +
                          'committer Synthetic <synthetic@example.invalid> 1 +0000\n\nfixture\n').encode()
                payload = (HEAD + ' commit ' + str(len(header)) + '\n').encode() + header + b'\n'
                return actual_popen([sys.executable, '-c',
                    'import sys;sys.stdin.buffer.read();sys.stdout.buffer.write(' + repr(payload) + ')'], **kwargs)
            with mock.patch.object(observation.subprocess, 'run', side_effect=result), \
                    mock.patch.object(observation.subprocess, 'Popen', side_effect=raw_commit):
                self.assertEqual(observation.cli_binding(Path(temp), HEAD), SOURCE)
                with self.assertRaises(observation.Invalid): observation.cli_binding(Path(temp), SOURCE)


class RealClockRoundCase(RoundCase):
    def round4(self, raw=None, *, cleanup=None, exit_code=0, stdout=None):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp); (folder/'xunit').mkdir()
            (folder/'xunit/execution.xml').write_text(xml())
            (folder/'stdout').write_bytes((output() if stdout is None else stdout).encode() + (frame(window('passed')) if raw is None else raw))
            (folder/'stderr').write_bytes(b'')
            row = dict(runner.blank_round(1), realclock=None, started=True, reason='NONE', exitCode=exit_code,
                       cleanupVerified=True, processesToClean=0, processesSurviving=0)
            row.update(cleanup or {})
            runner.read_round(row, ROOT, folder, folder/'xunit', HEAD, INVENTORY, METHODS, FILES,
                              summarise=lambda *_: dict(available=False,truncated=False,records=[]), source_head=SOURCE)
            return row

    def document4(self, row):
        return dict(schema=4, issue=60, environment='target', rootCause='UNKNOWN', status='RUNNING', setupReason='NONE',
                    **dict(PREPARED, checkoutHead=HEAD), sourceHead=SOURCE, buildSystem='default', plannedRounds=3, probeSeconds=60,
                    prepareSteps=7, prepareStepsCleaned=7, prepareProcessesToClean=0, inventory=len(INVENTORY),
                    rounds=[row, dict(runner.blank_round(2), realclock=None), dict(runner.blank_round(3), realclock=None)])



    def document5(self, row):
        document = self.document4(row)
        document['schema'] = 5
        for item in document['rounds']:
            item['attribution'] = attribution.unavailable('MISSING', attribution.original_outcome(item['realclock']))
        return document


class RealClockReportTests(RealClockRoundCase):
    def test_actual_read_round_and_v4_validator_preserve_exact_window_and_dual_heads(self):
        row = self.round4(); document = self.document4(row)
        self.assertTrue(row['passed'])
        runner.check_report(document, METHODS, FILES)
        runner.check_heads(document, HEAD, SOURCE)
        self.assertEqual(row['realclock']['window'], window('passed'))

    def test_missing_duplicate_and_watchdog_observation_cannot_pass_round(self):
        for raw in [b'', frame() + frame(), frame()]:
            with self.subTest(size=len(raw)):
                row = self.round4(raw)
                self.assertFalse(row['passed'])
                self.assertNotEqual(row['reason'], 'NONE')

    def test_v4_wrong_heads_unknown_fields_and_downgrade_cannot_pass_upload(self):
        document = self.document4(self.round4())
        for mutate in [lambda d:d['rounds'][0]['realclock'].update(sourceHead=HEAD),
                       lambda d:d['rounds'][0]['realclock'].update(checkoutHead=SOURCE),
                       lambda d:d['rounds'][0]['realclock'].update(raw=CANARY),
                       lambda d:d.update(schema=3)]:
            value = copy.deepcopy(document); mutate(value)
            with self.assertRaises(runner.Unsafe): runner.check_report(value, METHODS, FILES)

    def test_current_cli_upload_gate_rejects_a_legacy_schema_downgrade(self):
        document = self.document(self.read())
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / runner.REPORT_NAME).write_bytes(runner.check_report(document, METHODS, FILES))
            with self.assertRaises(runner.Unsafe):
                runner.validate(ROOT, folder, require_version=4)

    def test_legacy_v3_report_keeps_original_meaning(self):
        row = self.read(); document = self.document(row)
        self.assertEqual(document['schema'], 3)
        self.assertNotIn('realclock', document['rounds'][0])
        runner.check_report(document, METHODS, FILES)


class RealClockDescriptorSourceTests(unittest.TestCase):
    def test_actual_managed_repo_source_api_accepts_current_method(self):
        # No mocked ManagedRepo/SourceIndex: catches the R2 str-versus-Path bug.
        self.assertTrue(observation.checked_source(ROOT))

    def test_actual_source_descriptor_rejects_missing_symlink_and_multiple_links(self):
        with tempfile.TemporaryDirectory() as temp:
            parent = Path(temp).resolve()
            root = parent / 'repo'; root.mkdir()
            target = root / observation.FILE; target.parent.mkdir(parents=True)
            outside = parent / 'outside.swift'; outside.write_bytes((ROOT / observation.FILE).read_bytes())
            self.assertFalse(observation.checked_source(root))
            target.symlink_to(outside)
            self.assertFalse(observation.checked_source(root))
            target.unlink(); os.link(outside, target)
            self.assertFalse(observation.checked_source(root))
            target.unlink(); target.write_bytes(outside.read_bytes())
            self.assertTrue(observation.checked_source(root))


class RealClockVersionAndInputTests(RealClockRoundCase):
    def public_cli(self, document, *, gate=False, flags=None):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / runner.REPORT_NAME).write_text(json.dumps(document, sort_keys=True, indent=1) + '\n')
            if gate:
                # Execute the actual workflow's flags, not a textual claim that
                # a version word exists. Only substitute the isolated output and
                # the job's two controlled metadata inputs.
                workflow = json.loads((ROOT / '.github/workflows/koe-timer-diagnostics.yml').read_text())
                step = next(step for step in workflow['jobs']['timer-diagnostics']['steps'] if step.get('id') == 'safe')
                command = shlex.split(step['run'])
                index = command.index('tools/ci/run_timer_diagnostics.py')
                argv = command[index + 1:]
                argv[argv.index('--output') + 1] = str(folder)
                argv = [HEAD if part == '$GITHUB_SHA' else SOURCE if part == '$SOURCE_HEAD' else part for part in argv]
            else:
                argv = ['validate', '--output', str(folder), '--expected-head', HEAD, '--source-head', SOURCE, *(flags or [])]
            with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
                code = runner.main(argv)
            public = out.getvalue() + err.getvalue()
            self.assertFalse('Traceback' in public or CANARY in public)
            return code, json.loads(out.getvalue())

    def legacy(self):
        document = self.document(self.read())
        document.update(checkoutHead=HEAD, sourceHead=SOURCE)
        return document

    def test_general_validate_keeps_schema3_and_accepts_schema4(self):
        for document in (self.legacy(), self.document4(self.round4())):
            code, value = self.public_cli(document)
            self.assertEqual((code, value['safe']), (0, True))

    def test_actual_workflow_cli_gate_rejects_v3_and_accepts_bound_v4(self):
        code, value = self.public_cli(self.legacy(), gate=True)
        self.assertEqual((code, value['safe']), (1, False))
        # Legacy direct version4 acceptance is retained explicitly; workflow
        # now requires5 and cannot accept a schema4 downgrade.
        code, value = self.public_cli(self.document4(self.round4()), flags=['--require-version', '4'])
        self.assertEqual((code, value['safe']), (0, True))
        code, value = self.public_cli(self.document4(self.round4()), gate=True)
        self.assertEqual((code, value['safe']), (1, False))

    def test_actual_workflow_gate_checks_both_heads_and_unknown_fields(self):
        for name in ('checkoutHead', 'sourceHead'):
            with self.subTest(field=name):
                document = self.document5(self.round4()); document[name] = 'b' * 40
                document['rounds'][0]['realclock'][name] = 'b' * 40
                # Internally consistent wrong identity must reach the actual
                # workflow's --expected-head / --source-head comparison.
                runner.check_report(document, METHODS, FILES)
                code, value = self.public_cli(document, gate=True)
                self.assertEqual((code, value['safe']), (1, False))
        document = self.document5(self.round4()); document['raw'] = CANARY
        self.assertEqual(self.public_cli(document, gate=True)[0], 1)

    def test_root_types_reject_with_unsafe_and_public_fixed_result(self):
        for document in ([], None, 3, CANARY):
            with self.subTest(root_type=type(document).__name__):
                with self.assertRaises(runner.Unsafe): runner.check_report(document, METHODS, FILES)
                code, value = self.public_cli(document)
                self.assertEqual((code, value), (1, dict(check='timer-diagnostics', safe=False, reason='REPORT_UNAVAILABLE_OR_UNSAFE')))

    def test_missing_unknown_wrong_type_and_wrong_version_do_not_leak(self):
        valid = self.document4(self.round4())
        variants = [{}, {'schema': 4}, dict(valid, schema=True), dict(valid, schema=5), dict(valid, raw=CANARY)]
        missing = copy.deepcopy(valid); del missing['rounds'][0]['cleanupVerified']; variants.append(missing)
        wrong = copy.deepcopy(valid); wrong['rounds'][0]['executed'] = True; variants.append(wrong)
        unknown = copy.deepcopy(valid); unknown['rounds'][0]['realclock']['raw'] = CANARY; variants.append(unknown)
        for document in variants:
            with self.subTest(schema=document.get('schema')):
                with self.assertRaises(runner.Unsafe): runner.check_report(document, METHODS, FILES)
                self.assertEqual(self.public_cli(document)[0], 1)

    def test_explicit_version_gate_is_strict_without_changing_legacy_default(self):
        legacy = self.legacy()
        self.assertEqual(self.public_cli(legacy)[0], 0)
        self.assertEqual(self.public_cli(legacy, flags=['--require-version', '3'])[0], 0)
        self.assertEqual(self.public_cli(legacy, flags=['--require-version', '4'])[0], 1)
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / runner.REPORT_NAME).write_bytes(runner.check_report(legacy, METHODS, FILES))
            for bad in (True, 5, '4'):
                with self.subTest(version_type=type(bad).__name__), self.assertRaises(runner.Unsafe):
                    runner.validate(ROOT, folder, require_version=bad)


class RealClockSessionTests(RealClockRoundCase):
    def run_rows(self, results, *, explicit_v4=True, interrupt_at=None):
        calls = []
        def prepare(session):
            metadata = dict(PREPARED, checkoutHead=HEAD) if explicit_v4 else PREPARED
            session.report.update(metadata, prepareSteps=7, prepareStepsCleaned=7, inventory=len(INVENTORY))
        def one(session, row):
            calls.append(row['round'])
            if row['round'] == interrupt_at:
                row['started'] = True
                raise KeyboardInterrupt()
            row.update(copy.deepcopy(results[len(calls) - 1]), round=row['round'])
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(runner.Session, 'prepare', prepare), \
                mock.patch.object(runner.Session, 'round', one), contextlib.redirect_stdout(io.StringIO()):
            folder = Path(temp)
            kwargs = dict(report_version=4) if explicit_v4 else {}
            session = runner.Session(ROOT, folder, target=False, expected_head=None,
                                     source_head=SOURCE if explicit_v4 else None, **kwargs)
            code = session.run()
            value = runner.validate(ROOT, folder)
        return code, calls, value

    def test_default_direct_session_is_legacy_schema3_without_observation_fields(self):
        code, calls, value = self.run_rows([self.read()] * 3, explicit_v4=False)
        self.assertEqual((code, calls, value['schema'], value['status']), (0, [1, 2, 3], 3, 'ALL_ROUNDS_PASSED'))
        self.assertTrue(all('realclock' not in row for row in value['rounds']))

    def test_explicit_schema4_session_keeps_all_original_gates_and_can_pass(self):
        good = self.round4()
        code, calls, value = self.run_rows([good] * 3)
        self.assertEqual((code, calls, value['schema'], value['status']), (0, [1, 2, 3], 4, 'ALL_ROUNDS_PASSED'))
        self.assertEqual(value['rootCause'], 'UNKNOWN')
        self.assertTrue(all(row['realclock']['window'] == window('passed') for row in value['rounds']))

    def test_schema4_missing_invalid_and_foreign_observation_preserve_other_rounds(self):
        good = self.round4()
        for bad_observation, reason in ((None, 'MISSING'), ({'raw': CANARY}, 'INVALID'),
                                        (dict(good['realclock'], sourceHead=HEAD), 'INVALID')):
            with self.subTest(reason=reason):
                bad = dict(good, realclock=bad_observation)
                code, calls, value = self.run_rows([good, bad, good])
                self.assertEqual((code, calls, value['status']), (1, [1, 2, 3], 'EVIDENCE_INCOMPLETE'))
                self.assertEqual([row['passed'] for row in value['rounds']], [True, False, True])
                self.assertEqual(value['rounds'][1]['realclock']['reason'], reason)
                self.assertEqual(value['rounds'][0], dict(good, round=1))
                self.assertEqual(value['rounds'][2], dict(good, round=3))
                self.assertFalse(CANARY in json.dumps(value))

    def test_schema4_nonzero_product_exit_and_failure_reason_survive_observation(self):
        good = self.round4()
        bad = self.round4(frame(), exit_code=1, stdout=output(failed=True))
        self.assertEqual((bad['exitCode'], bad['reason'], bad['passed']), (1, 'TESTS_FAILED', False))
        code, calls, value = self.run_rows([good, bad, good])
        self.assertEqual((code, calls, value['status']), (1, [1, 2, 3], 'ROUND_FAILED'))
        self.assertEqual(value['rounds'][1]['exitCode'], 1)
        self.assertEqual(value['rounds'][1]['reason'], 'TESTS_FAILED')
        self.assertEqual(value['rounds'][1]['realclock']['window']['outcome'], 'watchdog')

    def test_schema4_save_preserves_a_missing_observation_without_secondary_unsafe(self):
        good = self.round4()
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            session = runner.Session(ROOT, folder, target=False, expected_head=HEAD, source_head=SOURCE, report_version=4)
            report = self.document4(good)
            report['rounds'] = [dict(copy.deepcopy(good), round=i) for i in (1, 2, 3)]
            report['status'] = 'ALL_ROUNDS_PASSED'
            report['rounds'][1]['realclock'] = None
            session.report = report
            session.save()
            value = runner.validate(ROOT, folder, HEAD, SOURCE, require_version=4)
        self.assertEqual(value['status'], 'EVIDENCE_INCOMPLETE')
        self.assertEqual([row['passed'] for row in value['rounds']], [True, False, True])
        self.assertEqual(value['rounds'][1]['realclock']['reason'], 'MISSING')

    def test_schema4_interrupt_after_start_retains_prior_round_and_unknown_cleanup(self):
        good = self.round4()
        code, calls, value = self.run_rows([good], interrupt_at=2)
        self.assertEqual((code, calls, value['status'], value['setupReason']), (78, [1, 2], 'SETUP_FAILED', 'INTERRUPTED'))
        self.assertEqual(value['rounds'][0], dict(good, round=1))
        row = value['rounds'][1]
        self.assertEqual((row['started'], row['passed'], row['reason']), (True, False, 'INTERRUPTED'))
        self.assertEqual(row['realclock']['status'], 'unavailable')
        self.assertIsNone(row['processesSurviving'])
        self.assertFalse(row['cleanupVerified'])
        self.assertFalse(value['rounds'][2]['started'])
        self.assertIsNone(value['rounds'][2]['realclock'])

    def test_schema4_unverified_cleanup_still_stops_after_the_bad_round(self):
        good = self.round4()
        bad = self.round4(cleanup=dict(processesToClean=None, processesSurviving=None, cleanupVerified=False))
        code, calls, value = self.run_rows([good, bad, good])
        self.assertEqual((code, calls, value['status']), (1, [1, 2], 'EVIDENCE_INCOMPLETE'))
        self.assertEqual(value['rounds'][1]['reason'], 'CLEANUP_UNVERIFIED')
        self.assertFalse(value['rounds'][2]['started'])
        self.assertIsNone(value['rounds'][1]['processesSurviving'])

    def test_schema4_observation_read_error_retains_completed_round_and_actual_cleanup(self):
        # Real Session.round/read_round/run/save; only the executable invocation
        # is replaced with synthetic output. Second output is deliberately absent.
        calls = []
        def prepare(session):
            session.report.update(dict(PREPARED, checkoutHead=HEAD), prepareSteps=7, prepareStepsCleaned=7, inventory=len(INVENTORY))
            session.scratch = scratch; session.env = {}; session.inventory = INVENTORY
            session.test = ['SYNTHETIC_SWIFT_NOT_EXECUTED']
        def execute(argv, *, directory, **kwargs):
            calls.append(1)
            if len(calls) == 1:
                (directory / 'stdout').write_bytes(output().encode() + frame(window('passed')))
                (directory / 'stderr').write_bytes(b'')
                Path(argv[argv.index('--xunit-output') + 1]).write_text(xml())
            return runner.Outcome(0, 'NONE', 0, runner.Cleanup(0, 0, True))
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(runner.Session, 'prepare', prepare), \
                mock.patch.object(runner, 'execute', execute), contextlib.redirect_stdout(io.StringIO()):
            folder = Path(temp) / 'safe'; folder.mkdir(); scratch = Path(temp) / 'scratch'; scratch.mkdir()
            session = runner.Session(ROOT, folder, target=False, expected_head=HEAD, source_head=SOURCE, report_version=4)
            code = session.run()
            value = runner.validate(ROOT, folder, HEAD, SOURCE, require_version=4)
        self.assertEqual((code, len(calls), value['setupReason']), (78, 2, 'INTERNAL'))
        self.assertTrue(value['rounds'][0]['passed'])
        self.assertEqual(value['rounds'][1]['realclock']['status'], 'unavailable')
        self.assertTrue(value['rounds'][1]['cleanupVerified'])
        self.assertEqual(value['rounds'][1]['processesSurviving'], 0)
        self.assertFalse(value['rounds'][2]['started'])

    def test_schema4_source_read_exception_is_unavailable_and_not_an_aborted_parse(self):
        with mock.patch.object(observation, 'checked_source', side_effect=OSError(CANARY)):
            row = self.round4()
        self.assertEqual(row['realclock']['status'], 'unavailable')
        self.assertFalse(row['passed'])
        self.assertTrue(row['canonicalVerified'] and row['inventoryMatches'] and row['cleanupVerified'])
        self.assertEqual(row['exitCode'], 0)
        self.assertFalse(CANARY in json.dumps(row))
        runner.check_report(self.document4(row), METHODS, FILES)

    def test_production_cli_run_explicitly_uses_schema4_and_cannot_downgrade(self):
        def prepare(session):
            session.report.update(dict(PREPARED, checkoutHead=HEAD), prepareSteps=1, prepareStepsCleaned=1)
            raise runner.SetupFailure('KOEKIT_BUILD')
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(runner.Session, 'prepare', prepare), \
                contextlib.redirect_stdout(io.StringIO()):
            folder = Path(temp) / 'current'
            code = runner.main(['run', '--local', '--output', str(folder), '--expected-head', HEAD, '--source-head', SOURCE])
            value = runner.validate(ROOT, folder, HEAD, SOURCE, require_version=4)
            rejected = Path(temp) / 'downgrade'
            bad = runner.main(['run', '--output', str(rejected), '--source-head', SOURCE, '--require-version', '3'])
        self.assertEqual((code, value['schema'], value['status']), (78, 4, 'SETUP_FAILED'))
        self.assertTrue(all(row['realclock'] is None and not row['started'] for row in value['rounds']))
        self.assertEqual(bad, 1)
        self.assertFalse(rejected.exists())


if __name__ == '__main__':
    unittest.main()
