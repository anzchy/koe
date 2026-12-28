"""CI49R1-F1: push.before is not an accepted baseline. All Git/needs are mock.

Only integration push selection changes: PR ADR narrowing remains valid. These
tests exercise the actual shared event_scope, CLI and reducers without asking
GitHub for old status, running native tools, or reusing a previous GREEN result.
"""
from contextlib import redirect_stdout
import copy
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import ci_scope as scope

PREVIOUS = '1' * 40
CODE_A = 'a' * 40
DOC_B = 'b' * 40
ADR = 'docs/adr/0005-swift-core-boundaries.md'
CODE_INPUT = 'apps/apple/KoeKit/Package.swift'
POLICY = json.loads((ROOT / scope.POLICY_PATH).read_text())
FULL = {'python', 'credentials', 'macos', 'ios', 'probe', 'app', 'command'}
OBSERVATIONS = []  # Receipt runner may record actual reducer outcomes, not tests.


class PushScopeTests(unittest.TestCase):
    def git(self, *, before=CODE_A, head=DOC_B, paths=(ADR,), checked=None):
        """Valid nonzero ancestry and actual policy contents at both endpoints."""
        calls = []
        def run(argv, **kwargs):
            calls.append(list(argv))
            self.assertEqual(argv[0], 'git', 'test must not launch a native or remote tool')
            self.assertFalse(kwargs.get('shell', False))
            if argv[1:] == ['rev-parse', 'HEAD']:
                text = (head if checked is None else checked) + '\n'
            elif argv[1] == 'merge-base':
                self.assertEqual(set(argv[2:]), {before, head})
                text = before + '\n'
            elif argv[1] == 'diff':
                self.assertIn(before, argv); self.assertIn(head, argv)
                self.assertIn('-z', argv); self.assertIn('--no-renames', argv)
                text = '\0'.join(paths) + ('\0' if paths else '')
            elif argv[1] == 'show':
                self.assertIn(argv[-1], (before + ':' + scope.POLICY_PATH, head + ':' + scope.POLICY_PATH))
                text = json.dumps(POLICY)
            else:
                self.fail('unexpected Git operation in pure classification control')
            return subprocess.CompletedProcess(argv, 0, text, '')
        return run, calls

    def event(self, event, *, before=CODE_A, head=DOC_B, paths=(ADR,), checked=None):
        run, calls = self.git(before=before, head=head, paths=paths, checked=checked)
        return scope.event_scope(ROOT, event=event, base=before, expected_head=head, run=run), calls

    def cli(self, workflow, event, *, before=CODE_A, checked=None):
        filename, classifier = {'p1': ('koe-p1.yml', 'changes'),
                                'delegator': ('koe-delegator.yml', 'inspect')}[workflow]
        doc = json.loads((ROOT / '.github/workflows' / filename).read_text())
        # Exercise the real common entry point selected by each actual workflow.
        step = next(s for s in doc['jobs'][classifier]['steps'] if 'ci_scope.py classify' in s.get('run', ''))
        self.assertEqual(step['env']['CI_EVENT'], '${{ github.event_name }}')
        self.assertEqual(step['env']['EXPECTED_HEAD'], '${{ github.sha }}')
        self.assertIn('CI_BASE', step['env'])
        self.assertTrue(doc['concurrency']['cancel-in-progress'])
        run, calls = self.git(before=before, checked=checked)
        with tempfile.TemporaryDirectory() as temp:
            output_file = Path(temp) / 'outputs'
            env = dict(CI_EVENT=event, CI_BASE=before, EXPECTED_HEAD=DOC_B,
                       GITHUB_OUTPUT=str(output_file))
            output = io.StringIO()
            with patch.dict('os.environ', env, clear=True), patch.object(scope, 'invoke', side_effect=run), redirect_stdout(output):
                code = scope.main(['classify'])
            values = dict(line.split('=', 1) for line in output_file.read_text().splitlines()) if output_file.exists() else {}
        payload = json.loads(output.getvalue())
        if code == 0:
            self.assertEqual(json.loads(values['scope']), payload)
            self.assertEqual(values['head'], DOC_B)
        return code, payload, values, calls

    def needs_without_native(self, workflow, head=DOC_B):
        # Explicit job identities: no product-native/command proof is supplied.
        # Credential/inspect success does not prove Kit/CLI/iOS/Probe/App execution.
        if workflow == 'p1':
            return {'changes': {'result': 'success', 'outputs': {'head': head}},
                    'python-contracts': {'result': 'success', 'outputs': {'head': head}},
                    'credential-safety': {'result': 'success', 'outputs': {'head': head}},
                    'swift-macos': {'result': 'skipped', 'outputs': {}},
                    'swift-ios': {'result': 'skipped', 'outputs': {}},
                    'command-safety': {'result': 'skipped', 'outputs': {}}}
        return {'inspect': {'result': 'success', 'outputs': {'head': head}},
                'apple-probe': {'result': 'skipped', 'outputs': {}}}

    def test_non_initial_adr_push_must_select_every_lane(self):
        selected, _ = self.event('push')
        self.assertTrue(selected['comparison_ok'])
        self.assertEqual(selected['head'], DOC_B)
        self.assertEqual(set(selected['lanes']), FULL,
                         'nonzero push.before has no accepted-baseline guarantee')

    def test_pr_same_adr_diff_still_selects_only_python_and_credentials(self):
        selected, calls = self.event('pull_request')
        self.assertTrue(selected['comparison_ok'])
        self.assertEqual(selected['head'], DOC_B)
        self.assertEqual(set(selected['lanes']), {'python', 'credentials'})
        self.assertTrue(any(c[1] == 'diff' for c in calls))
        self.assertEqual(sum(c[1] == 'show' for c in calls), 2)

    def test_initial_push_and_manual_entry_remain_full(self):
        for event, before in (('push', '0' * 40), ('workflow_dispatch', CODE_A)):
            with self.subTest(event=event):
                selected, _ = self.event(event, before=before)
                self.assertTrue(selected['comparison_ok'])
                self.assertEqual(set(selected['lanes']), FULL)

    def test_checked_head_mismatch_never_produces_successful_scope(self):
        for event, before in (('push', CODE_A), ('push', '0' * 40),
                              ('pull_request', CODE_A), ('workflow_dispatch', CODE_A)):
            with self.subTest(event=event, initial=before == '0' * 40):
                with self.assertRaisesRegex(ValueError, 'CHECKOUT_HEAD_MISMATCH'):
                    self.event(event, before=before, checked=CODE_A)
        for workflow in ('p1', 'delegator'):
            with self.subTest(workflow=workflow):
                code, payload, outputs, _ = self.cli(workflow, 'push', checked=CODE_A)
                self.assertNotEqual(code, 0)
                self.assertIs(payload['passed'], False)
                self.assertNotIn('scope', outputs)

    def test_p1_and_delegator_cli_nonzero_before_push_are_full(self):
        for workflow in ('p1', 'delegator'):
            with self.subTest(workflow=workflow):
                code, selected, outputs, _ = self.cli(workflow, 'push')
                self.assertEqual(code, 0)
                self.assertEqual(set(selected['lanes']), FULL)
                self.assertEqual(outputs['apple'], 'true')

    def test_p1_and_delegator_cli_pr_same_diff_keeps_approved_narrowing(self):
        for workflow in ('p1', 'delegator'):
            with self.subTest(workflow=workflow):
                code, selected, outputs, _ = self.cli(workflow, 'pull_request')
                self.assertEqual(code, 0)
                self.assertEqual(set(selected['lanes']), {'python', 'credentials'})
                self.assertEqual(outputs['apple'], 'false')

    def code_then_docs(self, workflow):
        first, _ = self.event('push', before=PREVIOUS, head=CODE_A, paths=(CODE_INPUT,))
        self.assertTrue(first['comparison_ok'])
        self.assertEqual(set(first['lanes']), FULL)
        native_jobs = ('swift-macos', 'swift-ios', 'command-safety') if workflow == 'p1' else ('apple-probe',)
        first_verdicts = {}
        for state in ('failure', 'cancelled', 'in_progress'):
            needs_a = self.needs_without_native(workflow, CODE_A)
            for name in native_jobs:
                needs_a[name]['result'] = state
            verdict = scope.workflow_status(needs_a, first, head=CODE_A, workflow=workflow)
            self.assertFalse(verdict)
            first_verdicts[state] = verdict
        second, _ = self.event('push', before=CODE_A, head=DOC_B, paths=(ADR,))
        self.assertTrue(second['comparison_ok'])
        needs_b = self.needs_without_native(workflow)
        verdict = scope.workflow_status(needs_b, second, head=DOC_B, workflow=workflow)
        OBSERVATIONS.append(dict(workflow=workflow, code_A_scope=first, code_A_final=first_verdicts,
                                 doc_B_scope=second, doc_B_needs=needs_b,
                                 doc_B_final=verdict, skipped_acceptance_jobs=list(native_jobs),
                                 product_native_or_command_success_proofs=sum(
                                     needs_b[name]['result'] == 'success' for name in native_jobs)))
        self.assertFalse(verdict,
                         'A had no full success, B only changed ADR, and no native success exists at B')

    def test_code_then_docs_push_cannot_green_p1_without_native_success(self):
        self.code_then_docs('p1')

    def test_code_then_docs_push_cannot_green_delegator_without_native_success(self):
        self.code_then_docs('delegator')

    def test_pr_same_current_needs_can_legitimately_green_both_final_statuses(self):
        selected, _ = self.event('pull_request')
        for workflow in ('p1', 'delegator'):
            with self.subTest(workflow=workflow):
                self.assertTrue(scope.workflow_status(self.needs_without_native(workflow), selected,
                                                     head=DOC_B, workflow=workflow))

    def test_real_reducers_require_selected_native_success_for_full_scope(self):
        selected, _ = self.event('push', before='0' * 40)
        for workflow in ('p1', 'delegator'):
            with self.subTest(workflow=workflow):
                missing = self.needs_without_native(workflow)
                self.assertFalse(scope.workflow_status(missing, selected, head=DOC_B, workflow=workflow))
                complete = copy.deepcopy(missing)
                for row in complete.values():
                    row.update(result='success', outputs={'head': DOC_B})
                self.assertTrue(scope.workflow_status(complete, selected, head=DOC_B, workflow=workflow))


if __name__ == '__main__':
    unittest.main()
