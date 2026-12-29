"""C2 + CI speedup integration. Real Python/bootstrap/shell; fake native tools."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import ci_plan
import ci_scope
import prepare_pr46_host as host


class ShellHostTimingTests(unittest.TestCase):
    def run_case(self, disposition='passed', *, source='complete', bootstrap='regular', stale=None):
        from test_ci_workflow import AppleScriptOrchestrationTests
        from test_ci_package_locks import production
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            environment, log = AppleScriptOrchestrationTests().fixture(root)
            # Use the approved interpreter, not the macOS Python SDK locator.
            production(root)
            ci = root / 'tools/ci'; ci.mkdir(parents=True)
            for name in ('apple_ci.sh', 'ci_timing.py', 'verify_package_locks.py',
                         'verify_swift_execution.py', 'replay_summary.py', 'prepare_pr46_host.py',
                         'native_package_graph.py', 'delivery_policy.py'):
                (ci / name).write_bytes((ROOT / 'tools/ci' / name).read_bytes())
            scripts = root / '.agents/skills/koe-delegator/scripts'; scripts.mkdir(parents=True)
            for name in ('check.py', 'preflight.py'):
                (scripts / name).write_bytes((ROOT / '.agents/skills/koe-delegator/scripts' / name).read_bytes())
            # A second adapter call is a bug: this installed poison must never run.
            (ci / 'ci_plan.py').write_text('raise SystemExit(91)\n')
            # Run the real retention query with its imports intact; inject an
            # absent/linked bootstrap only after query completion, before guards.
            adapter = root / 'bin/python3'
            adapter.write_text('#!' + sys.executable + '\nimport os,sys,subprocess\nfrom pathlib import Path\n'
                'if "--requires-retention-helper" in sys.argv:\n'
                ' code=subprocess.call([sys.executable,"-B",*sys.argv[1:]])\n'
                ' if code in (0,3) and ' + repr(bootstrap != 'regular') + ':\n'
                '  path=Path(' + repr(str(ci / 'prepare_pr46_host.py')) + ');path.unlink()\n'
                + ('  path.symlink_to(' + repr(str(ci / 'ci_plan.py')) + ')\n' if bootstrap == 'symlink' else '') +
                ' raise SystemExit(code)\n'
                'os.execv(' + repr(sys.executable) + ',[' + repr(sys.executable) + ',"-B",*sys.argv[1:]])\n')
            adapter.chmod(0o700)
            for index, name in enumerate(host.INPUTS):
                path = root / name
                if source == 'absent' or source == 'partial' and index == 1:
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                if index == 0 and source in ('symlink', 'dangling'):
                    target = root / 'synthetic-target'
                    if source == 'symlink': target.write_text('synthetic source')
                    path.symlink_to(target)
                else:
                    path.write_text('synthetic source, never compiled\n')
            location = root / host.RELATIVE
            if stale:
                (root / '.koe-evidence').mkdir(mode=0o700)
                location.parent.mkdir(mode=0o700)
                location.mkdir(parents=True, mode=0o700)
                binary = location / '.build/debug/PR46Host'; binary.parent.mkdir(parents=True)
                binary.write_text('stale fixture executable'); binary.chmod(0o700)
                if stale == 'owned':
                    (location / host.MARKER).write_text(json.dumps({'schema': 1, 'repository': str(root)}))
            if disposition == 'unsafe-parent':
                evidence = root / '.koe-evidence'; evidence.mkdir(exist_ok=True)
                outside = root / 'outside'; outside.mkdir()
                (evidence / 'c2-pr46-r1-red').symlink_to(outside, target_is_directory=True)
            before_locks = {p: p.read_bytes() for p in root.glob('apps/apple/*/Package.resolved')}
            # The original fake records every invocation. This extension only
            # simulates Swift's host outputs and structured test reports.
            tool = root / 'bin/swift'
            with tool.open('a') as stream:
                stream.write('\nargs=sys.argv[1:]\n'
                    'package=Path(args[args.index("--package-path")+1]) if "--package-path" in args else None\n'
                    'is_host=package is not None and str(package).endswith('+repr(host.RELATIVE)+')\n'
                    'mode='+repr(disposition)+'\n'
                    'if is_host and args[0]=="package":\n'
                    ' if mode=="resolve-failure": print("SYNTHETIC_PRIVATE_HOST_FAILURE"); raise SystemExit(17)\n'
                    ' data=json.loads(Path('+repr(str(root / 'apps/apple/KoeKit/Package.resolved'))+').read_text())\n'
                    ' if mode=="pin-drift": data["pins"][0]["state"]["version"]="7.12.2"\n'
                    ' (package/"Package.resolved").write_text(json.dumps(data))\n'
                    'if is_host and args[0]=="build":\n'
                    ' if mode=="build-failure": print("SYNTHETIC_PRIVATE_HOST_FAILURE"); raise SystemExit(23)\n'
                    ' if mode!="missing-binary":\n'
                    '  binary=package/".build/debug/PR46Host";binary.parent.mkdir(parents=True);binary.write_text("fresh fixture executable");binary.chmod(0o700)\n'
                    'if args[0]=="test":\n'
                    ' sys.dont_write_bytecode=True;sys.path.insert(0,'+repr(str(ROOT / 'tests'))+')\n'
                    ' from test_ci_environment import synthetic_domain_report\n'
                    ' print(synthetic_domain_report(args,layout="split"))\n')
            process = subprocess.run(['bash', str(ci / 'apple_ci.sh'), 'macos'], cwd=root,
                                     env=environment, capture_output=True, text=True)
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            timings = [json.loads(line[len('koe-ci-timing '):]) for line in process.stdout.splitlines()
                       if line.startswith('koe-ci-timing ')]
            self.assertNotIn('ab' * 16, process.stdout + process.stderr)
            self.assertNotIn('SYNTHETIC_PRIVATE_HOST_FAILURE', process.stdout + process.stderr)
            self.assertTrue(all(p.read_bytes() == data for p, data in before_locks.items()))
            binary = location / '.build/debug/PR46Host'
            details = dict(binary_text=binary.read_text() if binary.is_file() else None,
                           archives=len(list(location.parent.glob('.pr46-host-archive-*'))))
            return process, calls, timings, details

    def host_calls(self, calls):
        return [c for c in calls if '--package-path' in c
                and c[c.index('--package-path') + 1].endswith(host.RELATIVE)]

    def test_real_bootstrap_once_before_both_test_packages_with_timing_and_replay(self):
        process, calls, timing, _ = self.run_case()
        self.assertEqual(process.returncode, 0, process.stdout)
        hosts = self.host_calls(calls)
        self.assertEqual([c[0] for c in hosts], ['package', 'build'])
        build = hosts[1]
        self.assertEqual(build[build.index('--product') + 1], 'PR46Host')
        self.assertIn('--disable-automatic-resolution', build)
        self.assertIn('-enable-testing', build)
        for flag in ('--cache-path', '--config-path', '--security-path'):
            self.assertEqual(hosts[0][hosts[0].index(flag) + 1], build[build.index(flag) + 1])
        tests = [c for c in calls if c[0] == 'test']
        self.assertEqual([c[c.index('--package-path') + 1] for c in tests],
                         ['apps/apple/KoeKit', 'apps/apple/KoeCLI'])
        self.assertTrue(all(calls.index(build) < calls.index(c) for c in tests))
        self.assertEqual(process.stdout.count('PASS: pr46-host-build\n'), 1)
        self.assertNotIn('test-helper-build', process.stdout)
        self.assertIn('PASS: cli-contract-replay', process.stdout)
        self.assertIn('PASS: cli-replay-without-python-path', process.stdout)
        self.assertEqual(sum(r['stage'] == 'replay' for r in timing), 2)
        self.assertTrue({'resolve', 'build', 'test'} <= {r['stage'] for r in timing})
        self.assertTrue(all(r['exit_code'] == 0 and r['duration_seconds'] >= 0 for r in timing))
        self.assertTrue(all(not {'command', 'argv', 'evidence', 'executed', 'domains'} & set(r) for r in timing))

    def test_real_bootstrap_failures_block_full_tests_and_preserve_nonzero_timing(self):
        for failure in ('resolve-failure', 'build-failure', 'pin-drift', 'missing-binary'):
            with self.subTest(failure=failure):
                process, calls, timing, _ = self.run_case(failure)
                self.assertEqual(process.returncode, 78)
                self.assertFalse(any(c[0] == 'test' for c in calls))
                self.assertEqual(sum(c[0] == 'package' for c in self.host_calls(calls)), 1)
                self.assertIn('PR46_HOST_PREREQUISITE_FAILED', process.stdout)
                self.assertNotIn('PASS: pr46-host-build', process.stdout)
                self.assertEqual(timing[-1]['stage'], 'build')
                self.assertEqual(timing[-1]['exit_code'], 78)

    def test_source_and_bootstrap_guards_block_before_any_host_or_product_test(self):
        for source, bootstrap in (('partial', 'regular'), ('symlink', 'regular'),
                                   ('dangling', 'regular'), ('complete', 'absent'), ('complete', 'symlink')):
            with self.subTest(source=source, bootstrap=bootstrap):
                process, calls, _, _ = self.run_case(source=source, bootstrap=bootstrap)
                self.assertEqual(process.returncode, 78)
                self.assertEqual(self.host_calls(calls), [])
                self.assertFalse(any(c[0] == 'test' for c in calls))

    def test_owned_stale_host_is_archived_and_rebuilt_not_reused(self):
        process, calls, _, details = self.run_case(stale='owned')
        self.assertEqual(process.returncode, 0, process.stdout)
        self.assertEqual([c[0] for c in self.host_calls(calls)], ['package', 'build'])
        self.assertEqual(details, {'binary_text': 'fresh fixture executable', 'archives': 1})

    def test_foreign_or_unsafe_private_host_path_cannot_pass(self):
        for options in ({'stale': 'foreign'}, {'disposition': 'unsafe-parent'}):
            with self.subTest(options=options):
                process, calls, _, details = self.run_case(**options)
                self.assertEqual(process.returncode, 78)
                self.assertFalse(any(c[0] == 'test' for c in calls))
                self.assertEqual(self.host_calls(calls), [])
                if options.get('stale'):
                    self.assertEqual(details['binary_text'], 'stale fixture executable')

    def test_absent_feature_has_no_bootstrap_but_still_times_actual_product_tests(self):
        process, calls, timing, _ = self.run_case(source='absent')
        self.assertEqual(process.returncode, 0, process.stdout)
        self.assertEqual(self.host_calls(calls), [])
        self.assertTrue(any(c[0] == 'test' for c in calls))
        self.assertTrue(any(r['stage'] == 'test' for r in timing))


class C2OwnerExecutionTests(unittest.TestCase):
    def test_ci_only_real_plan_and_engine_never_add_or_build_pr46_host(self):
        from test_check import Checks
        with tempfile.TemporaryDirectory() as temp:
            repo = Path(temp).resolve(); helper = Checks(); helper.production_fixture(repo)
            for name in host.INPUTS:
                path = repo / name; path.parent.mkdir(parents=True, exist_ok=True); path.write_text('synthetic PR46 applicability')
            plan = ci_plan.plan_checks(repo, tools=dict.fromkeys(('swift', 'xcrun', 'xcodegen', 'xcodebuild'), 'mock'))
            self.assertEqual([row['name'] for row in plan['checks']],
                             ['probe-tests', 'native-app-build', 'python-native-regressions'])
            logs = repo / '.koe-evidence/ci'; calls = []; base = helper.strict_native_run(repo, logs, calls)
            def run(argv, **kwargs):
                if argv[:2] == ['swift', '--version']:
                    return subprocess.CompletedProcess(argv, 0, 'Apple Swift version 6.2.3', '')
                if argv[:2] == ['swift', 'test']:
                    calls.append(argv); self.assertIn('apps/apple/KoeProbe', argv)
                    target = Path(argv[argv.index('--xunit-output') + 1]); tree = ET.Element('testsuite', tests='1')
                    ET.SubElement(tree, 'testcase', classname='KoeProbeTests.One', name='one')
                    ET.ElementTree(tree).write(target)
                    return subprocess.CompletedProcess(argv, 0, '✔ Test run with 1 test in 1 suite passed', '')
                if all(name in argv for name in ci_plan.NATIVE_CLASSES):
                    return subprocess.CompletedProcess(argv, 0, 'Ran 11 tests in 0.1s\nOK\n', '')
                return base(argv, **kwargs)
            with patch.object(ci_plan.local_check, 'build_pr46_host', side_effect=AssertionError('CI-only does not own Kit')) as build:
                result = ci_plan.real_run(plan, run=run, log_root=logs)
            build.assert_not_called()
            self.assertEqual(result['status'], 'passed')
            self.assertEqual([r['name'] for r in result['checks']],
                             ['probe-tests', 'native-app-build', 'python-native-regressions'])
            self.assertFalse(any('--product' in argv and 'PR46Host' in argv for argv in calls))
            summary = ci_plan.execution_summary(result)
            self.assertEqual(summary['status'], 'passed')
            self.assertEqual(summary['checks'][0]['domains'], {'KoeProbeTests': 1})

    def test_full_local_kit_execution_still_inserts_one_real_host_build_row(self):
        from test_ci_pr46_host import PR46CheckerPrerequisiteTests
        fixture = PR46CheckerPrerequisiteTests(); fixture.setUp(); self.addCleanup(fixture.doCleanups)
        calls, result = fixture.check_run('success')
        self.assertEqual([c[1] for c in calls if c[0] == 'swift'], ['package', 'build', 'test'])
        rows = [r for r in result['checks'] if r['name'] == 'pr46-host-build']
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]['status'], rows[0]['kind'], rows[0]['executed'], rows[0]['test_count']),
                         ('passed', 'build', 1, 0))


class PushEventIsolationTests(unittest.TestCase):
    def test_push_and_manual_validate_head_without_consuming_before_or_policy(self):
        for event in ('push', 'workflow_dispatch'):
            for before in (None, 'invalid-before', 'a' * 40):
                with self.subTest(event=event, before=before):
                    calls = []
                    def run(argv, **kwargs):
                        calls.append(argv)
                        self.assertEqual(argv, ['git', 'rev-parse', 'HEAD'])
                        return subprocess.CompletedProcess(argv, 0, 'b' * 40, '')
                    selected = ci_scope.event_scope(ROOT, event=event, base=before,
                                                    expected_head='b' * 40, run=run)
                    self.assertTrue(selected['comparison_ok'])
                    self.assertEqual(set(selected['lanes']), ci_scope.LANES)
                    self.assertEqual(len(calls), 1)


if __name__ == '__main__':
    unittest.main()
