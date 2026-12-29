"""CI speedup RED contracts. No native tools; absent seams fail assertions.

Future helpers are exercised as functions, never accepted on file existence.
The fallback in owner_checks deliberately exposes today's actual Apple plan.
"""
import ast
from collections import Counter
import copy
import fnmatch
import importlib.util
import json
from pathlib import Path
import shlex
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / '.agents/skills/koe-delegator/scripts'
sys.path.insert(0, str(SCRIPTS))
import check as local_check

TOOLS = dict.fromkeys(('swift', 'xcrun', 'xcodegen', 'xcodebuild'), 'mock-only')
FULL = {'python', 'macos', 'ios', 'probe', 'app', 'command', 'credentials'}
POLICY = {'version': 1, 'rules': [
    {'glob': 'docs/**', 'lanes': ['python']},
    {'glob': 'apps/apple/KoeKit/**', 'lanes': sorted(FULL)},
    {'glob': 'tools/p0/**', 'lanes': ['python', 'macos', 'probe', 'command']},
]}
HEAD = 'a' * 40


def workflow(name):
    return json.loads((ROOT / '.github/workflows' / name).read_text())


def accepts(document, event, branch='feature/example'):
    """Evaluate the restricted Actions trigger grammar used by this project."""
    triggers = document['on']
    if event not in triggers:
        return False
    rule = triggers[event] or {}
    if 'paths' in rule or 'paths-ignore' in rule:
        raise AssertionError('required workflow may not use path-level filtering')
    if event != 'push':
        return True
    selected = 'branches' not in rule
    for pattern in rule.get('branches', []):
        negative = pattern.startswith('!')
        if fnmatch.fnmatchcase(branch, pattern.lstrip('!')):
            selected = not negative
    return selected and not any(fnmatch.fnmatchcase(branch, p) for p in rule.get('branches-ignore', []))


class SeamTests(unittest.TestCase):
    def seam(self, filename, name):
        path = ROOT / 'tools/ci' / filename
        if not path.is_file():
            self.fail(f'RED: behavior seam {filename}:{name} not implemented')
        spec = importlib.util.spec_from_file_location('speedup_' + path.stem, path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        result = getattr(module, name, None)
        self.assertTrue(callable(result), f'RED: missing callable {name}')
        return result


class TriggerContracts(unittest.TestCase):
    def test_feature_push_is_not_a_second_p1_run(self):
        self.assertFalse(accepts(workflow('koe-p1.yml'), 'push'))

    def test_master_and_spec_integration_push_stay_enabled(self):
        for branch in ('master', 'spec/35-local-library', 'spec/future/integration'):
            with self.subTest(branch=branch):
                self.assertTrue(accepts(workflow('koe-p1.yml'), 'push', branch))

    def test_pr_and_manual_entry_stay_enabled_without_path_filters(self):
        for event in ('pull_request', 'workflow_dispatch'):
            self.assertTrue(accepts(workflow('koe-p1.yml'), event))

    def test_pr_checkout_is_merged_tree_and_permissions_stay_read_only(self):
        for filename in ('koe-p1.yml', 'koe-delegator.yml'):
            doc = workflow(filename)
            self.assertNotIn('pull_request_target', doc['on'])
            self.assertEqual(doc['permissions'], {'contents': 'read'})
            for job in doc['jobs'].values():
                for step in job['steps']:
                    if step.get('uses', '').startswith('actions/checkout@'):
                        self.assertNotIn('ref', step.get('with', {}))
                        self.assertIs(step['with']['persist-credentials'], False)
                    self.assertNotIn('continue-on-error', step)


class OwnerContracts(SeamTests):
    def owner_checks(self):
        runs = [s.get('run', '') for s in workflow('koe-delegator.yml')['jobs']['apple-probe']['steps']]
        if any('check.py --profile apple ' in run for run in runs):
            return local_check.plan_checks(ROOT, 'apple', tools=TOOLS)['checks']
        # The replacement must be wired to the workflow, not an unused helper.
        self.assertTrue(any('tools/ci/ci_plan.py' in run for run in runs))
        return self.seam('ci_plan.py', 'plan_checks')(ROOT, tools=TOOLS)['checks']

    def test_one_owner_for_each_shared_execution_domain(self):
        p1_runs = [s.get('run', '') for j in workflow('koe-p1.yml')['jobs'].values() for s in j['steps']]
        self.assertIn('bash tools/ci/apple_ci.sh macos', p1_runs)
        self.assertIn('bash tools/ci/apple_ci.sh ios', p1_runs)
        counts = Counter(i['name'] for i in self.owner_checks())
        # P1's actual apple_ci.sh commands own these domains already.
        for name in ('koekit-tests', 'cli-tests', 'cli-replay', 'ios-shared-build'):
            counts[name] += 1
        self.assertEqual({n: counts[n] for n in ('koekit-tests', 'cli-tests', 'cli-replay', 'ios-shared-build')},
                         dict.fromkeys(('koekit-tests', 'cli-tests', 'cli-replay', 'ios-shared-build'), 1))

    def test_probe_app_remain_and_python_discovery_is_not_duplicated(self):
        names = [i['name'] for i in self.owner_checks()]
        self.assertEqual(names.count('probe-tests'), 1)
        self.assertEqual(names.count('native-app-build'), 1)
        self.assertNotIn('python-regressions', names)

    def test_linux_skipped_native_regressions_keep_a_mac_owner(self):
        checks = self.owner_checks()
        legacy = [i for i in checks if i['name'] == 'python-regressions']
        if legacy:
            self.assertIn('discover', legacy[0]['argv'])
            self.assertIn('tests', legacy[0]['argv'])
        else:
            commands = [i['argv'] for i in checks]
            for klass in ('test_pr7_native.NativeLauncherTests', 'test_pr7_builders.BuilderIntegrationTests'):
                self.assertTrue(any(klass in argv for argv in commands), 'native-only Python coverage lost: ' + klass)

    def test_general_local_apple_contract_is_unchanged(self):
        plan = local_check.plan_checks(ROOT, 'apple', tools=TOOLS)
        names = [i['name'] for i in plan['checks']]
        for name in ('cli-replay', 'koekit-tests', 'cli-tests', 'probe-tests', 'ios-shared-build',
                     'native-app-build', 'contracts', 'command-safety', 'credentials',
                     'swift-credentials', 'python-regressions'):
            self.assertEqual(names.count(name), 1)
        self.assertLess(names.index('cli-replay'), names.index('koekit-tests'))
        kit = next(i for i in plan['checks'] if i['name'] == 'koekit-tests')
        self.assertEqual(set(kit['required_domains']), {'KoeKitTests', 'KoeStoreTests'})

    def test_independent_safety_jobs_and_broad_discovery_remain(self):
        jobs = workflow('koe-p1.yml')['jobs']
        for name, executable in (('command-safety', 'tools/ci/run_command_safety.py'),
                                 ('credential-safety', 'tools/ci/swift_credential_guard.py')):
            self.assertIn(name, jobs)
            self.assertTrue(any(executable in shlex.split(s.get('run', '')) for s in jobs[name]['steps']))
        self.assertTrue(any(s.get('run') == 'python -m unittest discover -s tests -v'
                            for s in jobs['python-contracts']['steps']))


class ScopeContracts(SeamTests):
    def classify(self, paths, base=None, head=None, comparison_ok=True):
        return self.seam('ci_scope.py', 'classify')(paths, base_policy=base or POLICY,
            head_policy=head or POLICY, comparison_ok=comparison_ok)

    def test_documentation_skips_native_but_keeps_credentials(self):
        out = self.classify(['docs/adr/0005-swift-core-boundaries.md'])
        self.assertEqual(set(out['lanes']), {'python', 'credentials'})

    def test_actual_transitive_inputs_fail_closed_to_full(self):
        paths = ['apps/apple/KoeKit/Package.swift', 'apps/apple/KoeCLI/Package.resolved',
                 'apps/apple/project.yml', 'tools/ci/apple_ci.sh',
                 '.github/workflows/koe-p1.yml', 'contracts/p0/v1/receive.json',
                 'tests/test_ci_swift_reports.py', '.agents/skills/koe-delegator/scripts/check.py']
        for path in paths:
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file())
                self.assertEqual(set(self.classify([path])['lanes']), FULL)

    def test_unknown_path_and_unavailable_comparison_cannot_narrow(self):
        for paths, ok in ((['unmapped/future.input'], True), ([], False),
                          (['docs/adr/0005-swift-core-boundaries.md'], False)):
            with self.subTest(paths=paths, comparison_ok=ok):
                self.assertEqual(set(self.classify(paths, comparison_ok=ok)['lanes']), FULL)

    def test_invalid_policy_and_unsafe_paths_cannot_narrow(self):
        for policy in ({'version': 99, 'rules': []}, {'version': 1, 'rules': [{'glob': '**', 'lanes': ['typo']}]}, {}):
            with self.subTest(policy=policy):
                out = self.seam('ci_scope.py', 'classify')(['docs/example.md'],
                    base_policy=policy, head_policy=POLICY, comparison_ok=True)
                self.assertEqual(set(out['lanes']), FULL)
        for path in ('../docs/example.md', '/docs/example.md', 'docs/../unknown', 'docs/a\nunknown'):
            self.assertEqual(set(self.classify([path])['lanes']), FULL)

    def test_base_and_head_rules_union_in_both_directions(self):
        old = copy.deepcopy(POLICY)
        old['rules'][0]['lanes'] = ['python', 'probe', 'app']
        for base, head in ((old, POLICY), (POLICY, old)):
            self.assertEqual(set(self.classify(['docs/adr/0005-swift-core-boundaries.md'], base, head)['lanes']),
                             {'python', 'credentials', 'probe', 'app'})

    def test_policy_edit_always_runs_full_even_if_both_rules_say_docs_only(self):
        for path in ('tools/ci/ci_scope.py', 'tools/ci/ci_scope_rules.json'):
            self.assertEqual(set(self.classify([path])['lanes']), FULL)

    def test_renamed_input_union_is_required(self):
        out = self.classify(['apps/apple/KoeKit/Package.swift', 'docs/moved-manifest.md'])
        self.assertEqual(set(out['lanes']), FULL)

    def test_git_comparison_uses_both_policies_and_nul_paths_without_native_tools(self):
        classify_git = self.seam('ci_scope.py', 'classify_git')
        base = 'b' * 40
        calls = []
        old = copy.deepcopy(POLICY); old['rules'][0]['lanes'] = ['python', 'app']

        def run(argv, **kwargs):
            calls.append(argv)
            self.assertEqual(argv[0], 'git')
            self.assertFalse(kwargs.get('shell', False))
            if argv[1] == 'merge-base':
                self.assertEqual(set(argv[2:]), {base, HEAD})
                output = base + '\n'
            elif argv[1] == 'show':
                ref = argv[-1]
                self.assertIn(ref, (base + ':tools/ci/ci_scope_rules.json', HEAD + ':tools/ci/ci_scope_rules.json'))
                output = json.dumps(old if ref.startswith(base) else POLICY)
            elif argv[1] == 'diff':
                self.assertIn('-z', argv)
                self.assertIn('--no-renames', argv)
                self.assertIn(base, argv); self.assertIn(HEAD, argv)
                output = 'docs/adr/0005-swift-core-boundaries.md\0'
            else:
                self.fail('unexpected git action in pure classification')
            return subprocess.CompletedProcess(argv, 0, output, '')

        out = classify_git(ROOT, base=base, head=HEAD, run=run)
        self.assertEqual(set(out['lanes']), {'python', 'credentials', 'app'})
        self.assertEqual(out['head'], HEAD)
        self.assertTrue(out['comparison_ok'])
        self.assertEqual(sum(c[1] == 'show' for c in calls), 2)

    def test_merge_base_or_git_failure_cannot_produce_narrow_success(self):
        classify_git = self.seam('ci_scope.py', 'classify_git')
        for mode in ('exit', 'exception', 'malformed'):
            def run(argv, **kwargs):
                if mode == 'exception':
                    raise OSError('synthetic git unavailable')
                return subprocess.CompletedProcess(argv, 1 if mode == 'exit' else 0,
                                                   '' if mode == 'exit' else 'not-a-commit', '')
            with self.subTest(mode=mode):
                out = classify_git(ROOT, base='b' * 40, head=HEAD, run=run)
                self.assertEqual(set(out['lanes']), FULL)
                self.assertFalse(out['comparison_ok'])


class FinalStatusContracts(SeamTests):
    def verdict(self, results, selected=('python', 'credentials'), comparison_ok=True):
        return self.seam('ci_scope.py', 'final_status')(
            {'head': HEAD, 'lanes': list(selected), 'comparison_ok': comparison_ok}, results, head=HEAD)

    def rows(self):
        return {n: {'head': HEAD, 'result': 'success'} for n in ('python', 'credentials')}

    def test_selected_success_and_unselected_skip_are_distinct(self):
        rows = self.rows(); rows['app'] = {'head': HEAD, 'result': 'skipped'}
        self.assertTrue(self.verdict(rows))

    def test_selected_skip_cancel_failure_missing_and_stale_never_pass(self):
        for state in ('skipped', 'cancelled', 'failure', 'pending', 'neutral'):
            rows = self.rows(); rows['python']['result'] = state
            self.assertFalse(self.verdict(rows))
        rows = self.rows(); del rows['credentials']
        self.assertFalse(self.verdict(rows))
        rows = self.rows(); rows['python']['head'] = 'b' * 40
        self.assertFalse(self.verdict(rows))

    def test_classifier_failure_empty_or_unknown_scope_cannot_pass(self):
        self.assertFalse(self.verdict(self.rows(), comparison_ok=False))
        self.assertFalse(self.verdict(self.rows(), selected=()))
        self.assertFalse(self.verdict(self.rows(), selected=('unknown',)))

    def test_classifier_and_final_check_are_always_wired(self):
        jobs = workflow('koe-p1.yml')['jobs']
        classifiers = [(n, j) for n, j in jobs.items() if any('tools/ci/ci_scope.py classify' in s.get('run', '') for s in j['steps'])]
        finals = [(n, j) for n, j in jobs.items() if any('tools/ci/ci_scope.py final' in s.get('run', '') for s in j['steps'])]
        self.assertEqual(len(classifiers), 1, 'RED: always-running classifier missing')
        self.assertEqual(len(finals), 1, 'RED: stable final status missing')
        self.assertNotIn('if', classifiers[0][1])
        final = finals[0][1]
        self.assertIn('always()', final.get('if', ''))
        self.assertEqual(set(final['needs']), set(jobs) - {finals[0][0]})


class FixturePilotContracts(SeamTests):
    def test_original_fixture_methods_keep_pass_zero_failure_and_local_dependency_contracts_under_mock(self):
        # Execute the actual existing assertions and fixture creation, replacing
        # only tool discovery/process execution. This is not native evidence.
        from test_ci_swift_reports import SwiftReportingIntegrationTests
        from run_command_safety import run_safety
        import re
        methods = (
            'test_real_filtered_swift_testing_count_and_no_match_failure',
            'test_real_failed_test_has_redacted_failure',
            'test_local_filesystem_dependency_needs_no_remote_resolution')
        observed = []; caches = []

        def execute(argv, **kwargs):
            self.assertEqual(argv[:2], ['/synthetic/swift', 'test'])
            self.assertIn('--disable-automatic-resolution', argv)
            self.assertEqual(kwargs['timeout'], 300)
            package = Path(argv[argv.index('--package-path') + 1])
            source = (package / 'Tests/ProbeTests/Probe.swift').read_text()
            suite = re.search(r'@Suite struct (\w+)', source).group(1)
            failed = '#expect(false)' in source
            manifest = (package / 'Package.swift').read_text()
            local = '.package(path:' in manifest
            if local:
                self.assertTrue((package.parent / 'FixtureDependency/Package.swift').is_file())
            observed.append((suite, failed, local))
            caches.append(argv[argv.index('--cache-path') + 1])
            target = Path(argv[argv.index('--xunit-output') + 1])
            target.write_text('<testsuite>' + (f'<testcase classname="{suite}" name="check()"/>'
                              if suite == 'CommandSafety' else '') + '</testsuite>')
            return subprocess.CompletedProcess(argv, int(failed), b'synthetic-private-output', b'')

        def run_fixture(case, root):
            return run_safety(root, swift='/synthetic/swift', disable_manifest_sandbox=True)

        with patch.object(SwiftReportingIntegrationTests, 'run_fixture', run_fixture), \
             patch('run_command_safety.tool_environment', return_value={'PATH': '/synthetic'}), \
             patch('run_command_safety.subprocess.run', side_effect=execute):
            for name in methods:
                case = SwiftReportingIntegrationTests(name)
                getattr(case, name)()
        self.assertEqual(observed, [('CommandSafety', False, False), ('DifferentSuite', False, False),
                                    ('CommandSafety', True, False), ('CommandSafety', False, True)])
        self.assertEqual(len(set(caches)), 4, 'each fixture retains its fresh cache')

    def test_ci_has_one_fixture_route_and_never_an_unbounded_pilot(self):
        runs = [s.get('run', '') for s in workflow('koe-p1.yml')['jobs']['swift-macos']['steps']]
        pilot = [shlex.split(run) for run in runs if 'tools/ci/fixture_processes.py' in run]
        serial = [run for run in runs if 'discover' in run and 'test_ci_swift_reports.py' in run]
        self.assertEqual(len(pilot) + len(serial), 1, 'fixture route must exist exactly once')
        if pilot:
            self.assertIn('--workers', pilot[0])
            self.assertIn(pilot[0][pilot[0].index('--workers') + 1], ('1', '2'))
        # Serial stays valid until root measures a benefit from the optional pilot.

    def test_existing_integration_inventory_retains_all_four_native_scenarios(self):
        tree = ast.parse((ROOT / 'tests/test_ci_swift_reports.py').read_text())
        klass = next(n for n in tree.body if isinstance(n, ast.ClassDef) and n.name == 'SwiftReportingIntegrationTests')
        methods = {n.name for n in klass.body if isinstance(n, ast.FunctionDef) and n.name.startswith('test_')}
        self.assertEqual(methods, {
            'test_real_filtered_swift_testing_count_and_no_match_failure',
            'test_real_failed_test_has_redacted_failure',
            'test_local_filesystem_dependency_needs_no_remote_resolution'})
        calls = [n for n in ast.walk(klass) if isinstance(n, ast.Call) and isinstance(n.func, ast.Attribute) and n.func.attr == 'run_fixture']
        self.assertEqual(len(calls), 4)

    def test_pilot_plan_preserves_exact_method_inventory_in_two_process_batches(self):
        plan = self.seam('fixture_processes.py', 'plan_cases')(ROOT, workers=2)
        expected = {'test_ci_swift_reports.SwiftReportingIntegrationTests.' + suffix for suffix in (
            'test_real_filtered_swift_testing_count_and_no_match_failure',
            'test_real_failed_test_has_redacted_failure',
            'test_local_filesystem_dependency_needs_no_remote_resolution')}
        self.assertEqual(set(plan['cases']), expected)
        self.assertEqual(len(plan['cases']), len(expected))
        self.assertEqual(plan['workers'], 2)
        self.assertEqual(plan['isolation'], 'process')
        # One test method contains passing + zero-match; no nested parallelism.
        self.assertEqual(plan['nested_workers'], 1)

    def test_worker_result_positive_and_zero_skip_failure_negative_controls(self):
        summarize = self.seam('fixture_processes.py', 'summarize')
        ids = ['passing-and-zero-match', 'failure-redaction', 'local-dependency']
        rows = [{'id': i, 'exit_code': 0, 'tests': 1, 'skipped': 0} for i in ids]
        good = summarize(ids, rows)
        self.assertTrue(good['passed']); self.assertEqual(good['executed'], 3)
        for key, value in (('exit_code', 1), ('tests', 0), ('skipped', 1)):
            bad = copy.deepcopy(rows); bad[0][key] = value
            self.assertFalse(summarize(ids, bad)['passed'])
        for bad in (rows[:-1], rows + rows[:1], rows + [{'id': 'foreign', 'exit_code': 0, 'tests': 1, 'skipped': 0}]):
            self.assertFalse(summarize(ids, bad)['passed'])

    def test_worker_launcher_is_bounded_and_preserves_failed_process_exit(self):
        run_cases = self.seam('fixture_processes.py', 'run_cases')
        ids = ['synthetic.Case.one', 'synthetic.Case.two', 'synthetic.Case.three']
        for failing in (False, True):
            active = set(); launched = []; peak = [0]

            class FakeProcess:
                def __init__(self, argv, **kwargs):
                    matches = [i for i in ids if i in argv]
                    if len(matches) != 1:
                        raise AssertionError('each process must run exactly one original unittest ID')
                    self.case = matches[0]; self.returncode = None
                    if '-B' not in argv or '-m' not in argv or 'unittest' not in argv:
                        raise AssertionError('worker must use bytecode-free unittest subprocess')
                    if kwargs.get('shell'):
                        raise AssertionError('no shell evaluation')
                    active.add(self.case); launched.append(self.case)
                    peak[0] = max(peak[0], len(active))

                def communicate(self, *args, **kwargs):
                    self.returncode = int(failing and self.case == ids[1])
                    active.discard(self.case)
                    return ('', 'Ran 1 test in 0.001s\n' + ('FAILED (failures=1)\n' if self.returncode else 'OK\n'))

                def poll(self):
                    self.communicate()
                    return self.returncode

                def wait(self, *args, **kwargs):
                    self.communicate()
                    return self.returncode

            out = run_cases(ids, workers=2, popen=FakeProcess)
            self.assertEqual(Counter(launched), Counter(ids))
            self.assertEqual(peak[0], 2, 'must fill two process slots, never three')
            self.assertEqual(active, set())
            self.assertEqual(out['passed'], not failing)
            self.assertEqual({r['id']: r['exit_code'] for r in out['results']},
                             {i: int(failing and i == ids[1]) for i in ids})


if __name__ == '__main__':
    unittest.main()
