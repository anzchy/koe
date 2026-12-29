"""Policy, Git and actual Actions-needs controls. No native commands or Git writes."""
import copy
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import ci_scope as scope

HEAD, BASE = 'a' * 40, 'b' * 40
POLICY = json.loads((ROOT / scope.POLICY_PATH).read_text())


class ClassifierTests(unittest.TestCase):
    def git(self, paths, *, failure=None, old=None, new=None):
        calls = []
        def run(argv, **kwargs):
            calls.append(argv)
            if argv[1] == 'merge-base':
                text = BASE + '\n'
            elif argv[1] == 'diff':
                text = '\0'.join(paths) + ('\0' if paths else '')
            else:
                self.assertEqual(argv[1], 'show')
                text = old if argv[-1].startswith(BASE) else new
                text = json.dumps(POLICY) if text is None else text
            if argv[1] == failure:
                return subprocess.CompletedProcess(argv, 1, '', 'private-marker')
            return subprocess.CompletedProcess(argv, 0, text, '')
        return run, calls

    def test_real_policy_narrows_only_enumerated_adr_documents(self):
        for rule in POLICY['rules']:
            self.assertTrue((ROOT / rule['glob']).is_file())
            self.assertEqual(set(scope.classify([rule['glob']], base_policy=POLICY, head_policy=POLICY)['lanes']),
                             {'python', 'credentials'})
        for path in ('docs/new.md', 'docs/fixtures/sample.json', 'docs/design/layout.html',
                     'docs/adr/new.md', 'tools/p0/build_support.py', 'GLOSSARY.md'):
            self.assertEqual(set(scope.classify([path], base_policy=POLICY, head_policy=POLICY)['lanes']), scope.LANES)

    def test_sensitive_inputs_override_even_overbroad_policy(self):
        dangerous = {'version': 1, 'rules': [{'glob': '**', 'lanes': ['python']}]}
        for path in ('apps/apple/project.yml', 'contracts/a.json', 'tests/fixture.xml',
                     'tools/ci/ci_scope_rules.json', '.github/workflows/koe-p1.yml', '.agents/test.py'):
            self.assertEqual(set(scope.classify([path], base_policy=dangerous, head_policy=dangerous)['lanes']), scope.LANES)

    def test_malformed_policies_never_narrow(self):
        for text in ('not-json', '{"version":1,"version":1,"rules":[]}',
                     '{"version":true,"rules":[]}', '{"version":1,"rules":[{"glob":"**","lanes":["python","python"]}]}'):
            run, _ = self.git(['docs/adr/0005-swift-core-boundaries.md'], old=text)
            out = scope.classify_git(ROOT, base=BASE, head=HEAD, run=run)
            self.assertFalse(out['comparison_ok'])
            self.assertEqual(set(out['lanes']), scope.LANES)

    def test_diff_and_policy_read_errors_fail_closed(self):
        for failing in ('merge-base', 'diff', 'show'):
            run, _ = self.git(['docs/adr/0005-swift-core-boundaries.md'], failure=failing)
            out = scope.classify_git(ROOT, base=BASE, head=HEAD, run=run)
            self.assertFalse(out['comparison_ok'])
            self.assertEqual(set(out['lanes']), scope.LANES)

    def test_policy_bootstrap_uses_valid_diff_and_full_scope(self):
        run, calls = self.git([scope.POLICY_PATH], failure='show')
        out = scope.classify_git(ROOT, base=BASE, head=HEAD, run=run)
        self.assertTrue(out['comparison_ok'])
        self.assertEqual(set(out['lanes']), scope.LANES)
        self.assertFalse(any(c[1] == 'show' for c in calls))

    def test_rename_addition_and_deletion_are_not_collapsed(self):
        run, calls = self.git(['apps/apple/KoeKit/Package.swift', 'docs/moved.md'])
        out = scope.classify_git(ROOT, base=BASE, head=HEAD, run=run)
        self.assertEqual(set(out['lanes']), scope.LANES)
        diff = next(c for c in calls if c[1] == 'diff')
        for flag in ('--no-renames', '-z', '--no-ext-diff', '--no-textconv'):
            self.assertIn(flag, diff)

    def test_truncated_nul_diff_and_unsafe_path_fail_comparison(self):
        for raw in ('docs/adr/0005-swift-core-boundaries.md', '../docs/a\0', 'docs/a\nkey\0'):
            original, _ = self.git([])
            def run(argv, **kwargs):
                return subprocess.CompletedProcess(argv, 0, raw, '') if argv[1] == 'diff' else original(argv, **kwargs)
            out = scope.classify_git(ROOT, base=BASE, head=HEAD, run=run)
            self.assertFalse(out['comparison_ok'])

    def test_event_full_manual_initial_push_and_head_mismatch(self):
        def run(argv, **kwargs):
            self.assertEqual(argv, ['git', 'rev-parse', 'HEAD'])
            return subprocess.CompletedProcess(argv, 0, HEAD, '')
        for event in ('workflow_dispatch', 'push'):
            out = scope.event_scope(ROOT, event=event, base='0' * 40, expected_head=HEAD, run=run)
            self.assertTrue(out['comparison_ok'])
            self.assertEqual(set(out['lanes']), scope.LANES)
        self.assertFalse(scope.event_scope(ROOT, event='unknown', base=BASE, expected_head=HEAD, run=run)['comparison_ok'])
        with self.assertRaises(ValueError):
            scope.event_scope(ROOT, event='pull_request', base=BASE, expected_head=BASE, run=run)


class ActualNeedsTests(unittest.TestCase):
    def fixture(self, workflow='p1', lanes=None):
        selected = set(lanes or scope.LANES)
        mapping = scope.P1_JOBS if workflow == 'p1' else scope.DELEGATOR_JOBS
        needs = {name: {'result': 'success' if selected.intersection(owned) else 'skipped',
                        'outputs': {'head': HEAD} if selected.intersection(owned) else {}}
                 for name, owned in mapping.items()}
        classifier = 'changes' if workflow == 'p1' else 'inspect'
        needs[classifier] = {'result': 'success', 'outputs': {'head': HEAD}}
        plan = dict(head=HEAD, lanes=sorted(selected), comparison_ok=True)
        return needs, plan

    def test_full_and_docs_only_actual_needs_pass_each_workflow(self):
        for workflow in ('p1', 'delegator'):
            for lanes in (scope.LANES, {'python', 'credentials'}):
                needs, plan = self.fixture(workflow, lanes)
                self.assertTrue(scope.workflow_status(needs, plan, head=HEAD, workflow=workflow))

    def test_each_selected_job_failed_cancelled_or_unattested_is_rejected(self):
        for workflow in ('p1', 'delegator'):
            needs, plan = self.fixture(workflow)
            for name in needs:
                for state in ('skipped', 'failure', 'cancelled', 'neutral', ''):
                    bad = copy.deepcopy(needs); bad[name]['result'] = state
                    self.assertFalse(scope.workflow_status(bad, plan, head=HEAD, workflow=workflow))
                for outputs in ({}, {'head': BASE}):
                    bad = copy.deepcopy(needs); bad[name]['outputs'] = outputs
                    self.assertFalse(scope.workflow_status(bad, plan, head=HEAD, workflow=workflow))

    def test_missing_extra_job_unknown_lane_or_invalid_scope_never_pass(self):
        needs, plan = self.fixture()
        for changes in ({}, {'unexpected': {'result': 'success'}}):
            self.assertFalse(scope.workflow_status(changes, plan, head=HEAD, workflow='p1'))
        for lanes in ([], ['unknown'], ['python', 'credentials', 'unknown'], ['python'], ['credentials', 'credentials']):
            bad = dict(plan, lanes=lanes)
            self.assertFalse(scope.workflow_status(needs, bad, head=HEAD, workflow='p1'))
        for bad in (dict(plan, head=BASE), dict(plan, comparison_ok=False)):
            self.assertFalse(scope.workflow_status(needs, bad, head=HEAD, workflow='p1'))

    def test_final_cli_checks_actual_checkout_and_fails_with_safe_output(self):
        needs, plan = self.fixture(lanes={'python', 'credentials'})
        env = dict(EXPECTED_HEAD=HEAD, CI_NEEDS=json.dumps(needs), CI_SCOPE=json.dumps(plan))
        def run(argv, **kwargs):
            self.assertEqual(argv, ['git', 'rev-parse', 'HEAD'])
            return subprocess.CompletedProcess(argv, 0, checked, '')
        for checked, expected in ((HEAD, 0), (BASE, 1)):
            output = io.StringIO()
            with patch.dict('os.environ', env, clear=True), patch.object(scope, 'invoke', side_effect=run), redirect_stdout(output):
                self.assertEqual(scope.main(['final']), expected)
            self.assertNotIn('Traceback', output.getvalue())
        checked = HEAD
        env['CI_NEEDS'] = 'private malformed JSON'
        with patch.dict('os.environ', env, clear=True), patch.object(scope, 'invoke', side_effect=run), redirect_stdout(io.StringIO()):
            self.assertEqual(scope.main(['final']), 1)


if __name__ == '__main__':
    unittest.main()
