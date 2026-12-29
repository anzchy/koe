"""R5 protection controls; frozen 60/12 tests are imported but never edited.

Real temporary Git/RunStore use the frozen Scenario fixture. Only external IO is
mocked; tests call the production collector, planner, policy, dispatcher and CLI.
"""
import contextlib
import copy
import inspect
import io
import json
import unittest
from test_delivery_policy_repair import Scenario, dp, preflight, dispatch, THREAD


class WorkReceiptControls(unittest.TestCase):
    def scenario(self):
        value = Scenario(self.id()); self.addCleanup(value.close)
        return value

    def plan(self, s, task):
        meta = s.store.load()['tasks'][task]
        return dict(task_id=task, pane='w2:p2', terminal='term_fixture', cwd=str(s.repo),
            branch='task/B', head=meta['head'], write_set=['file.txt'], delivery=meta['delivery'], pr=52)

    def test_only_store_context_can_enable_pending_work_preview(self):
        s = self.scenario(); b1 = s.b1(); s.advance_default()
        self.assertEqual(s.register('SYNC', b1, 'B1')['status'], 'pass')
        plan = self.plan(s, 'SYNC')
        plain = preflight.collect(plan, run=s.run, which=lambda _: None)
        self.assertEqual(preflight.validate_snapshot(plan, plain)['status'], 'blocked')
        counterfeit = dict(plan, _delivery_context=dict(state=s.store.load(), task_id='SYNC'))
        with self.assertRaises(preflight.PlanSchemaError):
            preflight.collect(counterfeit, run=s.run, which=lambda _: None)
        self.assertIn('task_context', inspect.signature(preflight.collect).parameters,
                      'protected store-context patch has not been applied')
        bound = preflight.collect(plan, run=s.run, which=lambda _: None,
                                  task_context=(s.store.load(), 'SYNC'))
        receipt = preflight.validate_snapshot(plan, bound)
        self.assertEqual(receipt['status'], 'ready')
        self.assertEqual(receipt['phase'], 'dispatch')
        self.assertEqual(receipt['assurance'], 'root_work')
        self.assertTrue(receipt['pending_sync'])
        self.assertEqual(bound['delivery_facts']['local_head'], b1)

    def test_dispatch_dry_run_uses_provided_store_without_writing_or_prompting(self):
        s = self.scenario(); b1 = s.b1(); s.advance_default()
        self.assertEqual(s.register('SYNC', b1, 'B1')['status'], 'pass')
        p = self.plan(s, 'SYNC'); brief = s.root / 'preview.md'; brief.write_text('Sync only this task.\nDONE')
        p.update(action_id='PREVIEW',event_id='PREVIEW-E',marker='DONE',thread=THREAD,brief_file=str(brief))
        meta = s.store.load()['tasks']['SYNC']
        s.store.accept_event(dict(id='preview-receipt',task_id='SYNC',
            **{key:meta[key] for key in ('attempt','base','head','source')}),
            [dict(id='PREVIEW',task_id='SYNC',kind='dispatch',payload={k:v for k,v in p.items() if k!='action_id'})])
        before=s.store.file.read_bytes()
        result=dispatch.execute_dispatch(p,s.store,'preview-owner',run=s.run,which=lambda _:None,dry_run=True)
        self.assertEqual(result['state'],'ready')
        self.assertTrue(result['preflight']['pending_sync'])
        self.assertEqual(s.store.file.read_bytes(),before)
        self.assertEqual(s.trace['prompts'],[])
        self.assertNotIn('mock_listener',s.trace['query_kinds'])
        changed=copy.deepcopy(p);changed['delivery']['continuation_of']='FORGED'
        with self.assertRaises(dispatch.DispatchError):
            dispatch.execute_dispatch(changed,s.store,'preview-owner',run=s.run,which=lambda _:None,dry_run=True)
        self.assertEqual(s.store.file.read_bytes(),before)

    def test_pending_conflict_requires_owned_and_allowed_dirty_files(self):
        s = self.scenario(); b1 = s.b1(); s.advance_default(); s.conflict()
        self.assertEqual(s.register('REPAIR', b1, 'B1')['status'], 'pass')
        (s.repo / 'other.txt').write_text('not in this task write set\n')
        outside = s.work('REPAIR', allowed=['file.txt', 'other.txt'], suffix='BAD-OWNER')
        self.assertEqual(outside['state'], 'blocked')
        self.assertIn('repair_dirty_outside_write_set', outside['preflight']['issues'])
        (s.repo / 'other.txt').unlink()
        unapproved = s.work('REPAIR', suffix='BAD-ALLOW')
        self.assertEqual(unapproved['state'], 'blocked')
        self.assertIn('unapproved_dirty_files', unapproved['preflight']['issues'])
        allowed = s.work('REPAIR', allowed=['file.txt'], suffix='AUTHORIZED')
        self.assertEqual(allowed['state'], 'started')
        self.assertEqual(len(s.trace['prompts']), 1)

    def test_work_root_check_still_binds_actual_head_and_branch(self):
        s = self.scenario(); s.b1()
        (s.repo / 'file.txt').write_text('actor advanced after registration\n'); s.commit('actor moved')
        result = s.root_check('B1', 'dispatch')
        self.assertEqual(result['status'], 'blocked'); self.assertIn('fixed_head_changed', result['issues'])
        self.assertEqual((result['phase'], result['assurance']), ('dispatch', 'root_work'))
        s.git('checkout', 'master')
        branch = s.root_check('B1', 'dispatch')
        self.assertEqual(branch['status'], 'blocked'); self.assertIn('local_branch_changed', branch['issues'])

    def test_pending_permission_cannot_be_obtained_from_continuation_payload(self):
        s = self.scenario(); s.b1(); s.advance_default()
        gathered = s.collect()['facts']
        r = copy.deepcopy(s.store.load()['tasks']['B1']['delivery'])
        r['default'] = copy.deepcopy(gathered['default'])
        r['continuation_of'] = 'nonexistent-predecessor'
        accepted = json.loads((s.repo / dp.POLICY_PATH).read_text())
        result = dp.evaluate(r, gathered, accepted, phase='dispatch')
        self.assertEqual(result['status'], 'blocked')
        self.assertIn('default_not_in_source', result['issues'])
        before = s.store.file.read_bytes()
        with self.assertRaisesRegex(ValueError, 'predecessor_unavailable'):
            s.register('FORGED', s.head(), 'nonexistent-predecessor')
        self.assertEqual(s.store.file.read_bytes(), before)

    def test_final_guard_rejects_work_routing_wrong_head_base_and_non_gate(self):
        s = self.scenario(); s.synced()
        work = s.root_check('B2', 'dispatch')
        self.assertEqual((work['status'], work['phase'], work['assurance']), ('pass', 'dispatch', 'root_work'))
        self.assertFalse(dp.is_final_policy_pass(work, head=s.b2, base=s.m1))
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'blocked')
        s.verification('B2'); final = s.root_check('B2', 'pr')
        self.assertTrue(dp.is_final_policy_pass(final, head=s.b2, base=s.m1))
        for update in (dict(phase='dispatch'), dict(assurance='root_work'), dict(phase='routing', assurance='routing'),
                       dict(source_head=s.b1_sha), dict(base_sha=s.m0), dict(formal=False)):
            with self.subTest(update=update):
                self.assertFalse(dp.is_final_policy_pass(dict(final, **update), head=s.b2, base=s.m1))
        self.assertFalse(dp.is_final_policy_pass(final, head=None, base=None))

    def test_unpublished_work_then_real_publish_and_new_evidence(self):
        s = self.scenario(); s.synced()
        (s.repo / 'file.txt').write_text('B3 unpublished repair\n'); local = s.commit('B3 local')
        registered = s.register('B3', local, 'B2')
        self.assertEqual(registered['status'], 'pass')
        self.assertEqual(s.work('B3')['state'], 'started')
        s.verification('B3')
        unpublished = s.root_check('B3', 'pr')
        self.assertEqual(unpublished['status'], 'blocked')
        self.assertEqual(unpublished['source_head'], s.b2)
        self.assertEqual(unpublished['local_head'], local)
        s.publish(); s.verification('B3')
        final = s.root_check('B3', 'pr')
        self.assertTrue(dp.is_final_policy_pass(final, head=local, base=s.m1))
        self.assertFalse(s.store.load()['authorization']['merge_default'])

    def test_read_only_subject_does_not_bind_its_checkout_as_work_head(self):
        s = self.scenario(); s.synced()
        r = copy.deepcopy(s.store.load()['tasks']['B2']['delivery'])
        # Fixed subject objects are published B2; checkout later advances locally.
        (s.repo / 'file.txt').write_text('unrelated subject checkout change\n'); s.commit('checkout advanced')
        facts = s.collect()['facts']
        accepted = json.loads((s.repo / dp.POLICY_PATH).read_text())
        normal = dp.evaluate(r, facts, accepted, phase='dispatch', continuation_verified=True)
        self.assertEqual(normal['status'], 'blocked')
        subject = dp.evaluate(r, facts, accepted, phase='dispatch', use_local_head=False)
        self.assertEqual(subject['status'], 'pass')
        self.assertEqual(subject['source_head'], s.b2)
        self.assertNotEqual(subject['local_head'], s.b2)

    def test_legacy_work_uses_local_target_relation_without_relaxing_published_gate(self):
        s = self.scenario(); s.b1(); s.advance_default(); s.conflict(); s.resolve()
        # Accepted-policy fixture for this pure phase predicate only. Root identity
        # authorization remains covered by the frozen real-RunStore legacy tests.
        entry = dict(repository=dp.REPOSITORY, pr=52, registration_id='fixture/legacy',
                     head_ref='task/B', base_ref='master', anchor=s.m0)
        accepted = dict(schema=1, version=1, repository=dp.REPOSITORY, legacy=[entry])
        r = copy.deepcopy(s.store.load()['tasks']['B1']['delivery'])
        r.update(mode='legacy', registration_id=entry['registration_id'], anchor=s.m0,
                 fixed_head=s.b2, default=dict(name='master',sha=s.m1,source='github_repo_ref'))
        adapter = dp.GitHubQuery(s.repo, pr=52, branch='task/B', head=s.b2,
                                accepted=accepted, registration=r, run=s.run)
        facts = dp.collect(dp.REPOSITORY, query=adapter)['facts']
        self.assertFalse(facts['base_is_ancestor']); self.assertTrue(facts['local_base_is_ancestor'])
        work = dp.evaluate(r, facts, accepted, phase='dispatch', continuation_verified=True)
        self.assertEqual(work['status'], 'pass')
        self.assertEqual(dp.evaluate(r, facts, accepted, phase='pr')['status'], 'blocked')
        self.assertEqual(dp.evaluate(None, facts, accepted, phase='routing')['status'], 'blocked')

    def test_invalid_phase_is_fixed_safe_value_before_io(self):
        class UnusedStore:
            def load(self): raise AssertionError('invalid phase must be rejected before IO')
        secret = 'INVALID:https://fixture.invalid/SECRET'
        for phase in (secret, [], {}, True, None, 'collection'):
            with self.subTest(phase=phase):
                for result in (dp.evaluate({}, {}, {}, phase=phase),
                               dp.check_root(UnusedStore(), 'T1', cwd='/', phase=phase)):
                    self.assertEqual(result['status'], 'blocked')
                    self.assertEqual(result['phase'], 'invalid')
                    self.assertEqual(result['assurance'], 'none')
                    self.assertFalse(result['formal'])
                    self.assertNotIn(secret, json.dumps(result))
        with contextlib.redirect_stdout(io.StringIO()) as stdout, contextlib.redirect_stderr(io.StringIO()) as stderr:
            code = dp.main(['--phase', secret])
        self.assertEqual(code, 1); self.assertEqual(stderr.getvalue(), '')
        self.assertNotIn(secret, stdout.getvalue())
        self.assertEqual(json.loads(stdout.getvalue())['issues'], ['invalid_phase'])

    def test_early_failures_and_non_gate_observations_keep_phase(self):
        s = self.scenario(); s.b1()
        for phase, assurance in (('dispatch', 'root_work'), ('pr', 'root_policy')):
            result = s.root_check('MISSING', phase)
            self.assertEqual((result['status'], result['phase'], result['assurance']), ('blocked', phase, assurance))
        s.git('checkout', 'master'); s.git('rm', dp.RUNNER_PATH, dp.POLICY_PATH)
        s.commit('pre-policy bootstrap fixture'); s.git('push', 'origin', 'master'); s.git('checkout', 'task/B')
        before = s.store.file.read_bytes()
        bootstrap = s.root_check('B1', 'pr')
        self.assertEqual((bootstrap['status'], bootstrap['phase'], bootstrap['assurance']),
                         ('bootstrap_required', 'pr', 'none'))
        self.assertFalse(bootstrap['formal']); self.assertFalse(dp.is_final_policy_pass(bootstrap, head=s.b1_sha, base=s.m0))
        restored = s.cli_check('B1', 'restore')
        self.assertEqual(restored['exit_code'], 0)
        self.assertEqual((restored['receipt']['status'], restored['receipt']['phase'], restored['receipt']['assurance']),
                         ('legacy_recoverable', 'restore', 'none'))
        self.assertFalse(restored['receipt']['formal']); self.assertEqual(s.store.file.read_bytes(), before)
        absent = dp.ci_check(s.repo, {}, run=s.run)
        self.assertEqual((absent['status'], absent['phase'], absent['assurance']), ('not_applicable', 'routing', 'none'))
        self.assertFalse(absent['formal'])
        for status in ('bootstrap_required', 'legacy_recoverable', 'not_applicable'):
            value = dp.receipt(status, phase='pr', assurance='root_policy', formal=True)
            self.assertFalse(value['formal']); self.assertEqual(value['assurance'], 'none')
        observed = dp.evaluate({}, {}, json.loads((s.repo / dp.POLICY_PATH).read_text()), phase='restore')
        self.assertEqual(observed['status'], 'legacy_recoverable')


if __name__ == '__main__': unittest.main()
