"""Public CLI execution receipts: synthetic executor results, never native tools."""
from contextlib import redirect_stdout
import copy
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import ci_plan

HEAD = 'a' * 40
MARKER = 'SYNTHETIC_PRIVATE_SUMMARY_SENTINEL'
PREFIX = 'koe-ci-execution '
MAIN_INVOCATIONS = 0


def result_fixture():
    return dict(status='passed', environment={'head': HEAD}, checks=[
        dict(name='probe-tests', status='passed', kind='swift', executed=37, skipped=0,
             exit_code=0, domains={'KoeProbeTests': 37}),
        dict(name='native-app-build', status='passed', kind='build', executed=1, skipped=0, exit_code=0),
        dict(name='python-native-regressions', status='passed', kind='python', executed=11, skipped=0, exit_code=0)],
        timing=[dict(schema=1, stage='test', lane='probe-app', duration_seconds=0.25,
                     exit_code=0, head=HEAD, python='3.12.12', architecture='arm64')])


class SummaryCLITests(unittest.TestCase):
    def call_main(self, result):
        global MAIN_INVOCATIONS
        MAIN_INVOCATIONS += 1
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp).resolve()
            # Deliberately differs from actual returned domains/head: the renderer
            # cannot obtain its observed counts from planned requirements.
            plan = dict(repo=str(repo), profile='ci-probe-app', status='ready', head='b' * 40,
                        checks=[dict(name='probe-tests', required_domains=['KoeProbeTests'], domains={'KoeProbeTests': 999})])
            output = io.StringIO()
            with patch.object(ci_plan, 'plan_checks', return_value=plan), \
                 patch.object(ci_plan, 'real_run', return_value=copy.deepcopy(result)) as execute, \
                 patch.object(ci_plan.local_check, 'write_output'), redirect_stdout(output):
                code = ci_plan.main(['--repo', str(repo), '--strict-26'])
            execute.assert_called_once_with(plan, strict_26=True)
        text = output.getvalue()
        self.assertNotIn(MARKER, text)
        self.assertNotIn('/private/', text)
        self.assertNotIn('Traceback', text)
        summaries = [json.loads(line[len(PREFIX):]) for line in text.splitlines() if line.startswith(PREFIX)]
        self.assertEqual(len(summaries), 1, 'CLI must publish one independent execution summary')
        return code, summaries[0], text

    def assert_invalid(self, result):
        code, summary, text = self.call_main(result)
        self.assertNotEqual(code, 0)
        self.assertEqual(summary, dict(schema=1, status='blocked', reason='CI_EXECUTION_SUMMARY_INVALID'))
        self.assertFalse(any(json.loads(line).get('status') == 'passed'
                             for line in text.splitlines() if line.startswith('{')))

    def test_success_uses_actual_head_counts_and_observed_probe_domain(self):
        code, summary, _ = self.call_main(result_fixture())
        self.assertEqual(code, 0)
        self.assertEqual(set(summary), {'schema', 'head', 'status', 'checks'})
        self.assertEqual((summary['schema'], summary['head'], summary['status']), (1, HEAD, 'passed'))
        self.assertEqual(summary['checks'], result_fixture()['checks'])
        self.assertEqual(summary['checks'][0]['domains'], {'KoeProbeTests': 37})

    def test_projection_never_publishes_private_or_unknown_fields(self):
        result = result_fixture()
        result.update(command=[MARKER], stdout=MARKER, stderr=MARKER, reason=MARKER, unknown=MARKER)
        result['environment'].update(command=MARKER, private_path='/private/' + MARKER)
        for row in result['checks']:
            row.update(argv=[MARKER], command=[MARKER], evidence='/private/' + MARKER,
                       stdout=MARKER, stderr=MARKER, reason=MARKER, sha256=MARKER,
                       test_names=[MARKER], unknown={'payload': MARKER})
        code, summary, _ = self.call_main(result)
        self.assertEqual(code, 0)
        self.assertEqual(summary['checks'], result_fixture()['checks'])

    def test_build_and_static_counts_retain_their_actual_kind(self):
        for kind in ('build', 'static'):
            with self.subTest(kind=kind):
                result = result_fixture(); result['checks'][1]['kind'] = kind
                code, summary, _ = self.call_main(result)
                self.assertEqual(code, 0)
                self.assertEqual(summary['checks'][1], result['checks'][1])
                self.assertNotIn('domains', summary['checks'][1])

    def test_invalid_or_missing_checked_head_cannot_succeed(self):
        for head in (None, True, '', 'A' * 40, HEAD + '\n', MARKER):
            with self.subTest(head_type=type(head).__name__):
                result = result_fixture(); result['environment']['head'] = head
                self.assert_invalid(result)
        result = result_fixture(); result['environment'] = {}
        self.assert_invalid(result)

    def test_unknown_names_states_kinds_or_domains_cannot_succeed(self):
        for key in ('name', 'status', 'kind'):
            with self.subTest(field=key):
                result = result_fixture(); result['checks'][0][key] = MARKER
                self.assert_invalid(result)
        result = result_fixture(); result['status'] = MARKER
        self.assert_invalid(result)
        result = result_fixture(); result['checks'][0]['domains'] = {MARKER: 37}
        self.assert_invalid(result)

    def test_counts_are_nonnegative_integers_not_booleans_or_coerced_values(self):
        for index in range(3):
            for field in ('executed', 'skipped'):
                for value in (True, -1, '1', 1.5, None):
                    with self.subTest(row=index, field=field, value_type=type(value).__name__):
                        result = result_fixture(); result['checks'][index][field] = value
                        self.assert_invalid(result)

    def test_domain_data_types_and_counts_are_checked_without_inference(self):
        for domains in (None, [], {}, {'KoeProbeTests': True}, {'KoeProbeTests': -1},
                        {'KoeProbeTests': '37'}, {'KoeProbeTests': 36}, {'KoeProbeTests': 0}):
            with self.subTest(domain_type=type(domains).__name__):
                result = result_fixture(); result['checks'][0]['domains'] = domains
                self.assert_invalid(result)
        result = result_fixture(); del result['checks'][0]['domains']
        self.assert_invalid(result)
        result = result_fixture(); result['checks'][1]['domains'] = {'KoeProbeTests': 1}
        self.assert_invalid(result)

    def test_missing_required_fields_or_check_rows_fail_closed_atomically(self):
        for field in ('name', 'status', 'kind', 'exit_code', 'executed', 'skipped'):
            with self.subTest(missing=field):
                result = result_fixture(); del result['checks'][1][field]
                self.assert_invalid(result)
        for field in ('checks', 'status', 'environment'):
            with self.subTest(missing=field):
                result = result_fixture(); del result[field]
                self.assert_invalid(result)
        for checks in ([], result_fixture()['checks'][:1], [*result_fixture()['checks'], result_fixture()['checks'][0]], {}, [MARKER]):
            with self.subTest(checks_type=type(checks).__name__):
                result = result_fixture(); result['checks'] = checks
                self.assert_invalid(result)

    def test_invalid_exit_codes_and_inconsistent_success_cannot_pass(self):
        for code in (True, '0', 1.5, None, 7):
            with self.subTest(code_type=type(code).__name__):
                result = result_fixture(); result['checks'][1]['exit_code'] = code
                self.assert_invalid(result)
        for field, value in (('executed', 0), ('skipped', 1), ('status', 'failed')):
            result = result_fixture(); result['checks'][1][field] = value
            self.assert_invalid(result)

    def test_failed_execution_keeps_its_real_exit_and_failure_status(self):
        for exit_code in (7, -9, 0):
            with self.subTest(exit_code=exit_code):
                result = result_fixture(); result['status'] = 'failed'
                row = result['checks'][0]
                row.update(status='failed', executed=0, exit_code=exit_code, reason=MARKER)
                del row['domains']  # Failed process has no verified domain receipt.
                code, summary, _ = self.call_main(result)
                self.assertNotEqual(code, 0)
                self.assertEqual(summary['status'], 'failed')
                self.assertEqual(summary['checks'][0]['status'], 'failed')
                self.assertEqual(summary['checks'][0]['exit_code'], exit_code)
                self.assertNotIn('domains', summary['checks'][0])

    def test_blocked_unstarted_check_does_not_invent_a_process_exit(self):
        result = result_fixture(); result['status'] = 'blocked'
        result['checks'][0].update(status='blocked', executed=0, exit_code=None)
        del result['checks'][0]['domains']
        code, summary, _ = self.call_main(result)
        self.assertNotEqual(code, 0)
        self.assertEqual(summary['checks'][0]['exit_code'], None)
        self.assertEqual(summary['checks'][0]['status'], 'blocked')

    def test_timing_field_set_and_values_stay_separate_and_unchanged(self):
        result = result_fixture()
        code, _, text = self.call_main(result)
        self.assertEqual(code, 0)
        timing = [json.loads(line[len('koe-ci-timing '):]) for line in text.splitlines() if line.startswith('koe-ci-timing ')]
        self.assertEqual(timing, result['timing'])
        self.assertFalse({'executed', 'skipped', 'kind', 'domains'} & set(timing[0]))


if __name__ == '__main__':
    unittest.main()
