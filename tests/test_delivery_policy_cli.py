"""PR51 DP51R1-F1: real dispatch.main argument/JSON entry, real inner executor.

Only the existing Scenario external IO is injected. No alternate policy, no
always-ready mock, and no production patch. CLI_CALLS is synthetic evidence.
"""
import contextlib
import copy
import hashlib
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from test_delivery_policy_repair import Scenario, THREAD, dispatch

REAL_EXECUTE = dispatch.execute_dispatch
CLI_CALLS = []
INNER_PREVIEWS = []


class DispatchCLIRed(unittest.TestCase):
    def scenario(self, label=''):
        value = Scenario(self.id() + '/' + label)
        self.addCleanup(value.close)
        return value

    def register_action(self, s, task, tag, *, include_delivery=True, kind='dispatch', overrides=None):
        meta = s.store.load()['tasks'][task]
        brief = s.root / (tag + '.md')
        brief.write_text('Work only on the registered task and fixed objects.\nUse the declared write set.\nDONE')
        p = dict(task_id=task, action_id=tag, event_id=tag + '-E', marker='DONE', thread=THREAD,
            brief_file=str(brief), pane='w2:p2', terminal='term_fixture', cwd=str(s.repo),
            branch=meta['source']['branch'], head=meta['head'], write_set=['file.txt'])
        if include_delivery:
            p['delivery'] = copy.deepcopy(meta['delivery'])
        if s.open_pr: p['pr'] = 52
        if overrides: p.update(copy.deepcopy(overrides))
        s.store.accept_event(dict(id=tag + '-receipt', task_id=task,
            **{key: meta[key] for key in ('attempt', 'base', 'head', 'source')}),
            [dict(id=tag, task_id=task, kind=kind, payload={key: value for key, value in p.items() if key != 'action_id'})])
        return p

    def ledger(self, s):
        state = s.store.load()
        files = {str(path.relative_to(s.store.root)): path.read_bytes()
                 for path in s.store.root.rglob('*') if path.is_file()}
        directories = sorted(str(path.relative_to(s.store.root)) for path in s.store.root.rglob('*') if path.is_dir())
        return dict(files=files, directories=directories, state=state)

    def summarized_ledger(self, image):
        return dict(files={name: dict(sha256=hashlib.sha256(data).hexdigest(), size=len(data))
                           for name, data in image['files'].items()}, directories=image['directories'],
                    revision=image['state']['revision'],
                    action_statuses={name: value['status'] for name, value in image['state']['actions'].items()},
                    tasks_sha256=hashlib.sha256(json.dumps(image['state']['tasks'], sort_keys=True).encode()).hexdigest())

    def cli(self, s, payload, *, with_store=True, dry_run=True, readonly=True):
        """Wrap the real executor only to inject IO; pass main's store unchanged."""
        s.agent_status = 'idle'
        filename = s.root / 'cli-payload.json'
        filename.write_text(json.dumps(payload))
        argv = ['dispatch.py', '--payload', str(filename), '--owner', 'cli-fixture-owner']
        if with_store: argv += ['--store', str(s.store.root)]
        if dry_run: argv += ['--dry-run']
        before = self.ledger(s)
        prompts_before = len(s.trace['prompts'])
        listeners_before = s.trace['query_kinds'].count('mock_listener')
        entered = []; rejected = []

        def injected(payload, store, owner, **kwargs):
            entered.append(dict(store_received=store is not None, dry_run=kwargs.get('dry_run')))
            try:
                return REAL_EXECUTE(payload, store, owner, run=s.run, which=lambda _: None, **kwargs)
            except dispatch.DispatchError as error:
                rejected.append(str(error))
                raise

        with patch.object(sys, 'argv', argv), patch.object(dispatch, 'execute_dispatch', side_effect=injected), \
                contextlib.redirect_stdout(io.StringIO()) as stdout, contextlib.redirect_stderr(io.StringIO()) as stderr:
            code = dispatch.main()
        result = json.loads(stdout.getvalue())
        after = self.ledger(s)
        registered = before['state']['actions'].get(payload['action_id'], {})
        event = dict(test=self.id(), scenario=s.trace['label'], argv=argv, dry_run=dry_run, with_store=with_store,
            payload=copy.deepcopy(payload), stdout=stdout.getvalue(),
            binding=dict(caller_task=payload['task_id'], action_task=registered.get('task_id'),
                action_kind=registered.get('kind'), caller_delivery_present='delivery' in payload,
                action_delivery_present='delivery' in registered.get('payload', {})),
            exit_code=code, result=result, actual_inner_calls=entered, inner_rejections=rejected,
            ledger_before=self.summarized_ledger(before), ledger_after=self.summarized_ledger(after),
            ledger_identical=before == after, prompt_delta=len(s.trace['prompts']) - prompts_before,
            listener_delta=s.trace['query_kinds'].count('mock_listener') - listeners_before,
            stderr=stderr.getvalue())
        CLI_CALLS.append(event)
        self.assertEqual(stderr.getvalue(), '')
        if readonly:
            self.assertEqual(after, before, 'CLI preview/rejection changed a durable file or state')
            self.assertEqual(event['prompt_delta'], 0)
            self.assertEqual(event['listener_delta'], 0)
        return event

    def reference_preview(self, s, payload, *, allow_validation_error=False):
        s.agent_status = 'idle'  # The prior mock worker is finished before this independent preview.
        before = self.ledger(s)
        prompts_before = len(s.trace['prompts'])
        listeners_before = s.trace['query_kinds'].count('mock_listener')
        try:
            out = REAL_EXECUTE(payload, s.store, 'reference-owner', run=s.run, which=lambda _: None, dry_run=True)
        except dispatch.DispatchError as error:
            if not allow_validation_error: raise
            out = dict(raised=str(error))
        after = self.ledger(s)
        INNER_PREVIEWS.append(dict(test=self.id(), task=payload['task_id'], action=payload['action_id'],
            result=copy.deepcopy(out), ledger_identical=after == before,
            ledger_before=self.summarized_ledger(before), ledger_after=self.summarized_ledger(after),
            prompt_delta=len(s.trace['prompts']) - prompts_before,
            listener_delta=s.trace['query_kinds'].count('mock_listener') - listeners_before))
        self.assertEqual(after, before)
        self.assertEqual(len(s.trace['prompts']), prompts_before)
        self.assertEqual(s.trace['query_kinds'].count('mock_listener'), listeners_before)
        return out

    def test_cli_store_rejects_missing_forged_cross_ticket_and_action_mismatch(self):
        s = self.scenario()
        s.git('branch', 'task/A', s.m0)
        self.assertEqual(s.register('A0', s.m0, issue=53, branch='task/A')['status'], 'pass')
        s.b1()
        cases = ('both-delete-delivery', 'caller-delete-delivery', 'caller-forged-delivery', 'cross-ticket', 'unknown-action')
        expected = {'both-delete-delivery': 'task_delivery_changed',
                    'caller-delete-delivery': 'action_payload_changed', 'caller-forged-delivery': 'action_payload_changed',
                    'cross-ticket': 'action_not_registered', 'unknown-action': 'action_not_registered'}
        for case in cases:
            canonical = self.register_action(s, 'B1', 'BIND-' + case,
                                             include_delivery=case != 'both-delete-delivery')
            caller = copy.deepcopy(canonical)
            if case == 'caller-delete-delivery': caller.pop('delivery')
            if case == 'caller-forged-delivery': caller['delivery']['origin_registration_id'] = 'FORGED'
            if case == 'cross-ticket': caller['task_id'] = 'A0'
            if case == 'unknown-action': caller['action_id'] = 'UNREGISTERED'
            preview = self.cli(s, caller)
            # Paired real CLI send: bind_action must reject before any claim/send.
            send = self.cli(s, caller, dry_run=False)
            self.assertEqual(send['result']['state'], 'blocked')
            self.assertEqual(send['exit_code'], 1)
            self.assertEqual(send['inner_rejections'], [expected[case]])
            with self.subTest(case=case, contract='cli_explicit_store_binding'):
                self.assertEqual(preview['result']['state'], 'blocked', json.dumps(preview['result']))
                self.assertEqual(preview['exit_code'], 1)

    def test_cli_store_previews_pending_sync_and_real_conflict_work(self):
        s = self.scenario(); b1 = s.b1(); s.advance_default()
        predecessor = 'B1'
        for stage in ('sync', 'conflict'):
            if stage == 'conflict': s.conflict()
            task = 'CLI-' + stage
            registration = s.register(task, b1, predecessor)
            self.assertEqual(registration['status'], 'pass'); self.assertTrue(registration['pending_sync'])
            p = self.register_action(s, task, 'PENDING-' + stage,
                                     overrides={'allowed_dirty': ['file.txt']} if stage == 'conflict' else None)
            reference = self.reference_preview(s, p)
            self.assertEqual(reference['state'], 'ready'); self.assertTrue(reference['preflight']['pending_sync'])
            preview = self.cli(s, p)
            with self.subTest(stage=stage, contract='cli_explicit_store_pending_sync'):
                self.assertEqual(preview['result']['state'], 'ready', json.dumps(preview['result']))
                self.assertEqual(preview['exit_code'], 0)
                self.assertTrue(preview['result']['preflight']['pending_sync'])
            # The real CLI's non-dry path already carries the store and may work.
            sent = self.cli(s, p, dry_run=False, readonly=False)
            self.assertEqual(sent['result']['state'], 'started'); self.assertEqual(sent['exit_code'], 0)
            self.assertEqual(sent['prompt_delta'], 1); self.assertEqual(sent['listener_delta'], 1)
            self.assertEqual(s.store.load()['actions'][p['action_id']]['status'], 'completed')
            s.verification(task)
            self.assertEqual(s.root_check(task, 'pr')['status'], 'blocked')
            self.assertEqual(s.routing()['status'], 'blocked')
            predecessor = task

    def audit_payload(self, s, tag, *, subject_task='B1'):
        s.git('checkout', 'master')
        if 'AUDIT' not in s.store.load()['tasks']:
            s.store.register_task('AUDIT', dict(issue=52, attempt='AUDIT', base=s.m0, head=s.m0,
                source=dict(cwd=str(s.repo), branch='master')))
        subject = s.store.load()['tasks']['B1']
        return self.register_action(s, 'AUDIT', tag, include_delivery=False, kind='audit', overrides=dict(
            read_only=True, write_set=[], read_strategy='git_objects', subject_task_id=subject_task,
            subject_delivery=subject['delivery'], subject=dict(cwd=str(s.repo), branch='task/B', base=s.m0, head=subject['head'])))

    def test_cli_store_binds_audit_subject_without_confusing_actor_head(self):
        s = self.scenario(); s.b1()
        legal = self.audit_payload(s, 'AUDIT-LEGAL')
        self.assertNotEqual(legal['head'], legal['subject']['head'])
        self.assertEqual(self.reference_preview(s, legal)['state'], 'ready')
        good = self.cli(s, legal)
        self.assertEqual(good['result']['state'], 'ready')
        bad_head = copy.deepcopy(legal); bad_head['subject']['head'] = s.m0
        guarded = self.cli(s, bad_head, with_store=False)
        self.assertEqual(guarded['result']['state'], 'blocked')
        self.assertIn('delivery_source_mismatch', guarded['result']['preflight']['issues'])
        bound_head = self.cli(s, bad_head)
        self.assertEqual(bound_head['result']['state'], 'blocked')
        self.assertEqual(bound_head['exit_code'], 1)
        self.assertEqual(bound_head['inner_rejections'], ['action_payload_changed'])
        self.assertNotIn('preflight', bound_head['result'])
        self.assertTrue(bound_head['ledger_identical'])
        self.assertEqual((bound_head['listener_delta'], bound_head['prompt_delta']), (0, 0))
        # Action/caller agree on a bad pointer; only the durable subject binding differs.
        bad_pointer = self.audit_payload(s, 'AUDIT-BAD-POINTER', subject_task='MISSING')
        preview = self.cli(s, bad_pointer)
        sent = self.cli(s, bad_pointer, dry_run=False)
        self.assertEqual(sent['result']['state'], 'blocked')
        self.assertEqual(sent['inner_rejections'], ['subject_delivery_changed'])
        with self.subTest(contract='cli_explicit_store_subject_binding'):
            self.assertEqual(preview['result']['state'], 'blocked', json.dumps(preview['result']))
            self.assertEqual(preview['exit_code'], 1)

    def test_illegal_audit_mode_preview_matches_real_rejection_without_preview_writes(self):
        s = self.scenario(); s.b1()
        # Valid ordinary-task schema, but illegal for a durable action of kind audit.
        p = self.register_action(s, 'B1', 'INVALID-AUDIT', kind='audit')
        before = self.ledger(s)
        preview = self.cli(s, p)
        inner = self.reference_preview(s, p, allow_validation_error=True)
        self.assertEqual(self.ledger(s), before)
        # Actual non-dry rejection keeps its existing blocked bookkeeping. This is
        # observed separately; neither preview may make these ledger writes.
        tasks_before = copy.deepcopy(s.store.load()['tasks'])
        rejected = self.cli(s, p, dry_run=False, readonly=False)
        self.assertEqual(rejected['result']['state'], 'blocked')
        self.assertEqual(rejected['result']['reason'], 'invalid_payload')
        self.assertEqual(rejected['exit_code'], 1)
        self.assertEqual(rejected['prompt_delta'], 0); self.assertEqual(rejected['listener_delta'], 0)
        self.assertEqual(s.store.load()['tasks'], tasks_before)
        self.assertEqual(s.store.load()['actions'][p['action_id']]['status'], 'blocked')
        with self.subTest(layer='cli', contract='audit_mode_rejection'):
            self.assertEqual(preview['result']['state'], 'blocked', json.dumps(preview['result']))
            self.assertEqual(preview['exit_code'], 1)
        with self.subTest(layer='inner_with_store', contract='audit_mode_rejection'):
            self.assertTrue(inner.get('state') == 'blocked' or inner.get('raised') == 'invalid_audit_mode', json.dumps(inner))

    def test_valid_registered_cli_preview_preserves_every_ledger_file_and_action(self):
        s = self.scenario(); s.b1()
        p = self.register_action(s, 'B1', 'VALID')
        out = self.cli(s, p)
        self.assertEqual(out['result']['state'], 'ready'); self.assertEqual(out['exit_code'], 0)
        self.assertEqual(s.store.load()['actions']['VALID']['status'], 'pending')
        self.assertEqual(self.reference_preview(s, p)['state'], 'ready')

    def test_no_store_preview_compatibility_and_actor_guard_remain(self):
        s = self.scenario(); s.b1()
        p = self.register_action(s, 'B1', 'PURE')
        pure = self.cli(s, p, with_store=False)
        self.assertEqual(pure['result']['state'], 'ready'); self.assertEqual(pure['exit_code'], 0)
        s.actor_override = {'pane_id': 'w9:p9'}
        actor = self.cli(s, p, with_store=False)
        self.assertEqual(actor['result']['state'], 'blocked')
        self.assertIn('pane_mismatch', actor['result']['preflight']['issues'])

    def test_real_cli_send_requires_store_and_rejects_actor_drift(self):
        s = self.scenario(); s.b1()
        p = self.register_action(s, 'B1', 'ACTOR')
        missing = self.cli(s, p, with_store=False, dry_run=False)
        self.assertEqual(missing['result']['state'], 'blocked'); self.assertEqual(missing['exit_code'], 1)
        self.assertEqual(missing['actual_inner_calls'], [])
        s.actor_override = {'terminal_id': 'term_changed'}
        drift = self.cli(s, p)
        self.assertEqual(drift['result']['state'], 'blocked')
        self.assertIn('terminal_mismatch', drift['result']['preflight']['issues'])

    def test_real_cli_send_and_final_published_verification_stay_strict(self):
        s = self.scenario(); s.synced()
        p = self.register_action(s, 'B2', 'PUBLISHED')
        self.assertEqual(self.cli(s, p)['result']['state'], 'ready')
        sent = self.cli(s, p, dry_run=False, readonly=False)
        self.assertEqual(sent['result']['state'], 'started'); self.assertEqual(sent['prompt_delta'], 1)
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'blocked')
        s.verification('B2')
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'pass')
        self.assertFalse(s.store.load()['authorization']['merge_default'])


if __name__ == '__main__': unittest.main()
