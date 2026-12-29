"""CI ownership, prerequisite compatibility and private diagnostic controls."""
import copy
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import ci_plan
import ci_scope
import apple_check_diagnostics as diagnostics


class PlanTests(unittest.TestCase):
    def test_actual_ci_engine_runs_only_owned_checks_and_requires_fresh_probe_domain_and_native_python_count(self):
        sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
        from test_check import Checks
        import xml.etree.ElementTree as ET
        for disposition in ('passed', 'wrong-domain', 'zero-python', 'skipped-python'):
            with self.subTest(disposition=disposition), tempfile.TemporaryDirectory() as temp:
                repo = Path(temp).resolve(); helper = Checks(); helper.production_fixture(repo)
                logs = repo / '.koe-evidence/ci'; calls = []
                base = helper.strict_native_run(repo, logs, calls)
                def run(argv, **kwargs):
                    if argv[:2] == ['swift', '--version']:
                        return subprocess.CompletedProcess(argv, 0, 'Apple Swift version 6.2.3', '')
                    if argv[:2] == ['swift', 'test']:
                        self.assertIn('apps/apple/KoeProbe', argv)
                        calls.append(argv)
                        xunit = Path(argv[argv.index('--xunit-output') + 1])
                        tree = ET.Element('testsuite', tests='1')
                        ET.SubElement(tree, 'testcase', classname=('OtherTests' if disposition == 'wrong-domain' else 'KoeProbeTests') + '.One', name='one')
                        ET.ElementTree(tree).write(xunit)
                        return subprocess.CompletedProcess(argv, 0, '✔ Test run with 1 test in 1 suite passed', '')
                    if all(c in argv for c in ci_plan.NATIVE_CLASSES):
                        calls.append(argv)
                        text = 'Ran 0 tests in 0.01s\nOK' if disposition == 'zero-python' else 'Ran 11 tests in 0.01s\nOK'
                        if disposition == 'skipped-python': text += ' (skipped=1)'
                        return subprocess.CompletedProcess(argv, 0, text, '')
                    return base(argv, **kwargs)
                plan = ci_plan.plan_checks(repo, tools=dict.fromkeys(('swift', 'xcrun', 'xcodegen', 'xcodebuild'), 'mock'))
                result = ci_plan.real_run(plan, run=run, log_root=logs)
                self.assertEqual(result['status'], 'passed' if disposition == 'passed' else 'failed')
                self.assertEqual([c['name'] for c in result['checks']], ['probe-tests', 'native-app-build', 'python-native-regressions'])
                self.assertFalse(any('apps/apple/KoeKit' in argv and argv[:2] == ['swift', 'test'] for argv in calls))
                if disposition == 'passed':
                    self.assertEqual(result['checks'][0]['domains'], {'KoeProbeTests': 1})

    def test_plan_omits_shared_domains_but_preserves_future_explicit_prerequisites(self):
        tools = dict.fromkeys(('swift', 'xcrun', 'xcodegen', 'xcodebuild'), 'mock-only')
        original = ci_plan.local_check.plan_checks(ROOT, 'apple', tools=tools)
        original['checks'].insert(0, dict(name='future-host-build', argv=['mock-host']))
        with patch.object(ci_plan.local_check, 'plan_checks', return_value=copy.deepcopy(original)):
            plan = ci_plan.plan_checks(ROOT, tools=tools)
        names = [r['name'] for r in plan['checks']]
        self.assertEqual(names, ['future-host-build', 'probe-tests', 'native-app-build', 'python-native-regressions'])
        self.assertFalse(set(names) & ci_plan.SHARED)
        self.assertTrue(all(c in plan['checks'][-1]['argv'] for c in ci_plan.NATIVE_CLASSES))

    def test_wrapper_uses_strict_engine_timed_calls_and_native_classes_cwd(self):
        head = 'a' * 40; calls = []
        def invoke(argv, **kwargs):
            calls.append((argv, kwargs))
            if argv[:2] == ['git', 'rev-parse']: output = head
            elif argv[0] == 'sw_vers': output = '26.2'
            elif argv[:2] == ['xcodebuild', '-version']: output = 'Xcode 26.2'
            elif argv[:2] == ['swift', '--version']: output = 'Apple Swift version 6.2.3'
            else: output = '26.2'
            return subprocess.CompletedProcess(argv, 0, output, '')
        plan = dict(repo=str(ROOT), status='ready')
        def engine(received, **kwargs):
            self.assertIs(received, plan); self.assertTrue(kwargs['strict_26'])
            kwargs['run']([sys.executable, '-m', 'unittest', *ci_plan.NATIVE_CLASSES], cwd=ROOT)
            kwargs['run'](['swift', 'test', '--package-path', 'apps/apple/KoeProbe'], cwd=ROOT)
            return dict(status='passed', environment={'head': head})
        with patch.object(ci_plan.local_check, 'real_run', side_effect=engine):
            result = ci_plan.real_run(plan, run=invoke)
        self.assertEqual(result['status'], 'passed')
        native = next(options for argv, options in calls if all(c in argv for c in ci_plan.NATIVE_CLASSES))
        self.assertEqual(native['cwd'], ROOT / 'tests')
        self.assertTrue(any(r['stage'] == 'test' for r in result['timing']))

    def test_environment_failure_or_head_drift_cannot_pass(self):
        context = dict(head='a' * 40, os='26.2', swift='6.2', xcode='26.2', sdk='26.2')
        plan = dict(repo=str(ROOT), status='ready')
        with patch.object(ci_plan, '_context', return_value=context), \
             patch.object(ci_plan.local_check, 'real_run') as engine:
            result = ci_plan.real_run(plan, run=lambda argv, **kw: subprocess.CompletedProcess(argv, 78, '', 'private'))
            self.assertEqual(result['status'], 'blocked'); engine.assert_not_called()
        with patch.object(ci_plan, '_context', return_value=context), \
             patch.object(ci_plan.local_check, 'real_run', return_value={'status': 'passed', 'environment': {'head': 'b' * 40}}):
            result = ci_plan.real_run(plan, run=lambda argv, **kw: subprocess.CompletedProcess(argv, 0, '', ''))
            self.assertEqual(result['status'], 'blocked')

    def test_integrated_pr46_helper_is_rebuilt_with_current_cache_contract_or_blocks(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); logs = root / 'logs'; logs.mkdir()
            files = ['apps/apple/KoeKit/Tests/KoeStoreTests/PR46RegressionSupport.swift',
                     'apps/apple/KoeCLI/Tests/KoeCLITests/PR46FailureHost.swift', 'tools/ci/prepare_pr46_host.py']
            for p in files:
                path = root / p; path.parent.mkdir(parents=True, exist_ok=True); path.write_text('synthetic')
            calls = []
            def run(argv, **kwargs):
                calls.append(argv); return subprocess.CompletedProcess(argv, 0, '', '')
            ci_plan.prepare_test_helpers(root, logs, run=run, locations=['--cache-path', 'fresh-cache'])
            self.assertEqual(len(calls), 1)
            self.assertIn('--build', calls[0]); self.assertIn('fresh-cache', calls[0])
            with self.assertRaisesRegex(ValueError, 'PR46_HOST_PREREQUISITE_FAILED'):
                ci_plan.prepare_test_helpers(root, logs, run=lambda argv, **kw: subprocess.CompletedProcess(argv, 1, '', 'private'))
            (root / files[-1]).unlink()
            with self.assertRaisesRegex(ValueError, 'PR46_HOST_BOOTSTRAP_REQUIRED'):
                ci_plan.prepare_test_helpers(root, logs, run=run)
            (root / files[0]).unlink(); (root / files[0]).symlink_to(root / 'missing')
            with self.assertRaises(ValueError): ci_plan.prepare_test_helpers(root, logs, run=run)

    def test_unknown_retention_harness_contract_cannot_reuse_old_binary(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); package = root / 'apps/apple/KoeKit'; package.mkdir(parents=True)
            (package / 'Package.swift').write_text('RetentionProcessHarness')
            with self.assertRaisesRegex(ValueError, 'RETENTION_HARNESS_INTEGRATION_REQUIRED'):
                ci_plan.prepare_test_helpers(root, root, run=lambda *a, **k: self.fail('native command executed'))

    def test_workflows_share_policy_check_head_and_keep_serial_fixture_route(self):
        for filename, classifier in (('koe-p1.yml', 'changes'), ('koe-delegator.yml', 'inspect')):
            doc = json.loads((ROOT / '.github/workflows' / filename).read_text())
            self.assertEqual(doc['on']['push']['branches'], ['master', 'spec/**'])
            job = doc['jobs'][classifier]
            self.assertNotIn('if', job)
            self.assertEqual(job['steps'][0]['with']['fetch-depth'], 0)
            self.assertTrue(any('ci_scope.py classify' in s.get('run', '') for s in job['steps']))
            for name, j in doc['jobs'].items():
                if name not in (classifier, 'final-status'):
                    self.assertTrue(any('ci_scope.py attest' in s.get('run', '') for s in j['steps']))
        p1 = json.loads((ROOT / '.github/workflows/koe-p1.yml').read_text())
        self.assertFalse(any('fixture_processes.py' in s.get('run', '') for s in p1['jobs']['swift-macos']['steps']))
        self.assertEqual(hashlib.sha256((ROOT / 'tests/test_ci_speedup_contract.py').read_bytes()).hexdigest(),
                         '47a06f6cabed8b083b9ee574a415cf545438dae62de1607bd8ff750db28db085')


class NativePythonDiagnosticTests(unittest.TestCase):
    def fixture(self):
        from test_apple_check_diagnostics import AppleFailureBundleTests
        fixture = AppleFailureBundleTests(); fixture.setUp(); self.addCleanup(fixture.doCleanups)
        return fixture

    def test_legacy_and_ci_native_rows_keep_bounded_python_redaction_and_fixed_bundle_path(self):
        for name in ('python-regressions', 'python-native-regressions'):
            fixture = self.fixture()
            fixture.eligible_summary([fixture.row(name, 'FAIL: test_keeps_copy (test_example.ExampleTests.test_keeps_copy)\nAssertionError: 0 != 1\nFAILED (failures=1)\n')])
            result = diagnostics.diagnose(fixture.repo)
            self.assertEqual(result['failures'][0]['check'], name)
            self.assertEqual(result['failures'][0]['records'][0]['test_id'], 'test_example.ExampleTests.test_keeps_copy')
            result = diagnostics.create_bundle(fixture.repo, **fixture.context())
            self.assertEqual(result['status'], 'created')
            self.assertEqual({p.name for p in fixture.output().iterdir()}, {'python-regressions.log', 'manifest.json', 'toolchain.json'})
            self.assertNotIn('python-native-regressions.log', {p.name for p in fixture.output().iterdir()})

    def test_alias_collision_is_not_allowed_to_overwrite_a_bundle_log(self):
        fixture = self.fixture()
        fixture.eligible_summary([fixture.row(n, 'FAILED (failures=1)\n') for n in ('python-regressions', 'python-native-regressions')])
        result = diagnostics.create_bundle(fixture.repo, **fixture.context())
        self.assertEqual(result['reason'], 'SUMMARY_INVALID')


if __name__ == '__main__':
    unittest.main()
