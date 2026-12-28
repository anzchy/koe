"""#50 RED: real entry-point regressions, preserved controls, future contracts.

Run with unittest discovery. All implemented evaluator/collector contracts execute;
protected entry-point wiring is reported separately until root applies its patch.
All external calls are mocked; RunStore writes only within TemporaryDirectory.
"""
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / '.agents/skills/koe-delegator/scripts'
sys.path.insert(0, str(SCRIPTS))
import preflight
import dispatch
from runtime import RunStore, StateError

A, B, C = 'a' * 40, 'b' * 40, 'c' * 40
REPO = 'anzchy/koe'
ANCHORS = {45: 'ade275a8ae4ecba2336081ff6255cc6db12542c0',
           49: '87312097ea97c0e15d63d81f60020539d0292622'}
BRANCHES = {45: 'task/40-retention-observations', 49: 'task/ci-speedup-owner-gates'}


def intent(default='master'):
    return dict(schema=1, policy_version=1, mode='short', repository=REPO,
                registration_id='T50-r1', ticket_branch='task/50-delivery',
                expected_target=default,
                default=dict(name=default, sha=A, source='github_repo_ref'))


def facts(default='master'):
    return dict(repository=REPO, verified_repository=True,
                default=dict(name=default, sha=A, source='github_repo_ref'),
                pr=dict(number=50, state='OPEN', head_ref='task/50-delivery',
                        base_ref=default, head_sha=B),
                branch_used=False, objects_available=True,
                default_is_ancestor=True, evidence_head=B, evidence_default=A)


def policy():
    # Accepted registry IDs are operator-pinned fixtures, not invented production IDs.
    return dict(schema=1, version=1, repository=REPO, legacy=[
        dict(repository=REPO, pr=n, registration_id='accepted-' + str(n),
             head_ref=BRANCHES[n], base_ref='spec/35-local-library', anchor=ANCHORS[n])
        for n in (45, 49)])


def fixture(default='master'):
    p = dict(task_id='T50', pane='w2:p2', terminal='term_fixture', cwd='/tmp/actor',
             branch='task/50-delivery', head=B, write_set=['docs/example.md'],
             delivery=intent(default))
    s = dict(agent=dict(pane_id=p['pane'], terminal_id=p['terminal'],
                        foreground_cwd=p['cwd'], agent_status='idle'),
             git=dict(root=p['cwd'], branch=p['branch'], head=B, dirty=[]),
             tools={}, packages=[], capabilities={}, delivery_facts=facts(default))
    return p, s


class ExistingEntryRED(unittest.TestCase):
    """Failures here execute existing production code, not a missing module."""
    def blocked(self, p, s):
        result = preflight.validate_snapshot(p, s)
        self.assertEqual(result['status'], 'blocked',
                         'delivery counterexample accepted by real preflight: ' + json.dumps(result))

    def test_wrong_spec_target(self):
        p, s = fixture(); s['delivery_facts']['pr']['base_ref'] = 'spec/35-local-library'
        self.blocked(p, s)

    def test_live_head_drift(self):
        p, s = fixture(); s['delivery_facts']['default']['sha'] = C
        self.blocked(p, s)

    def test_default_name_drift(self):
        p, s = fixture(); s['delivery_facts']['default']['name'] = 'main'
        self.blocked(p, s)

    def test_unavailable_ref(self):
        p, s = fixture(); s['delivery_facts']['default'] = None
        self.blocked(p, s)

    def test_cached_origin_ref_is_not_fresh(self):
        p, s = fixture(); s['delivery_facts']['default']['source'] = 'origin/master'
        self.blocked(p, s)

    def test_merged_ticket_branch_reuse(self):
        p, s = fixture(); s['delivery_facts']['branch_used'] = True
        self.blocked(p, s)

    def test_parallel_b_after_a_merges(self):
        p, s = fixture()
        # A and B legitimately start at A. A merges to C; actor B remains B.
        self.assertEqual(preflight.validate_snapshot(p, s)['status'], 'ready')
        s['delivery_facts']['default']['sha'] = C
        s['delivery_facts']['default_is_ancestor'] = False
        self.blocked(p, s)

    def test_missing_local_default_object(self):
        p, s = fixture(); s['delivery_facts']['objects_available'] = False
        self.blocked(p, s)

    def test_new_action_cannot_override_persisted_task_intent(self):
        with tempfile.TemporaryDirectory() as t:
            store = RunStore(Path(t) / 'state')
            store.initialize('red50', dict(repo=REPO, spec=50, issues=[50],
                integration_branch='spec/50', default_branch='master'), dict(merge_default=False))
            store.register_task('T50', dict(issue=50, delivery=intent()))
            changed = intent(); changed['expected_target'] = 'spec/35-local-library'
            payload = dict(task_id='T50', delivery=changed)
            store.accept_event(dict(id='E50', task_id='T50'),
                [dict(id='D50', task_id='T50', kind='dispatch', payload=payload)])
            # The action and caller agree; the durable task disagrees. Existing
            # bound_action compares only action vs caller, losing task intent.
            with self.assertRaises(dispatch.DispatchError):
                dispatch.bound_action(dict(payload, action_id='D50'), store)

    def test_dispatch_dry_run_does_not_accept_wrong_target(self):
        with tempfile.TemporaryDirectory() as t:
            p, s = fixture(); brief = Path(t) / 'brief.md'; brief.write_text('T50\nDONE')
            p.update(action_id='D50', event_id='E50', marker='DONE', brief_file=str(brief),
                     thread='00000000-0000-4000-8000-000000000001')
            s['delivery_facts']['pr']['base_ref'] = 'spec/35-local-library'
            before = brief.read_bytes()
            with patch.object(dispatch, 'collect', return_value=s), patch.object(
                    dispatch, 'invoke', side_effect=AssertionError('external call forbidden')):
                result = dispatch.execute_dispatch(p, None, 'fixture', dry_run=True,
                    run=lambda *a, **kw: self.fail('dry-run attempted external action'))
            self.assertEqual(brief.read_bytes(), before)
            self.assertEqual(list(Path(t).iterdir()), [brief])
            self.assertEqual(result['state'], 'blocked')


class PreservedControls(unittest.TestCase):
    def test_correct_target_master_and_main(self):
        for name in ('master', 'main'):
            with self.subTest(name=name):
                p, s = fixture(name)
                self.assertEqual(preflight.validate_snapshot(p, s)['status'], 'ready')

    def test_actor_subject_are_distinct_and_both_checked(self):
        p, s = fixture()
        p.update(read_only=True, write_set=[], read_strategy='git_objects',
                 subject=dict(cwd='/tmp/subject', base=A, head=C, branch='task/other'))
        subject_intent = intent(); subject_intent['ticket_branch'] = 'task/other'
        subject_intent['registration_id'] = 'SUBJECT-r1'
        p['subject_task_id'] = 'SUBJECT'
        subject_facts = facts(); subject_facts['pr'].update(head_ref='task/other', head_sha=C)
        subject_facts['evidence_head'] = C
        p['subject_delivery'] = subject_intent
        s['subject_delivery_facts'] = subject_facts
        s['subject'] = dict(p['subject'], cwd=str(Path(p['subject']['cwd']).resolve()),
                            base_exists=True, head_exists=True, is_ancestor=True)
        self.assertEqual(preflight.validate_snapshot(p, s)['status'], 'ready')
        bad = copy.deepcopy(s); bad['subject']['head'] = B
        self.assertEqual(preflight.validate_snapshot(p, bad)['status'], 'blocked')
        bad = copy.deepcopy(s); bad['git']['head'] = C
        self.assertEqual(preflight.validate_snapshot(p, bad)['status'], 'blocked')

    def store(self, path, **auth):
        store = RunStore(Path(path) / 'state')
        store.initialize('red50', dict(repo=REPO, spec=50, issues=[50],
            integration_branch='spec/50', default_branch='master'),
            dict(merge_spec=False, merge_default=False, **auth))
        return store

    def test_merge_default_still_rejected(self):
        with tempfile.TemporaryDirectory() as t:
            store = RunStore(Path(t) / 'state')
            with self.assertRaises(StateError):
                store.initialize('red50', dict(repo=REPO, spec=50, issues=[50],
                    integration_branch='spec/50', default_branch='master'), dict(merge_default=True))

    def test_default_cannot_be_legacy_integration(self):
        with tempfile.TemporaryDirectory() as t:
            with self.assertRaises(StateError):
                RunStore(Path(t) / 'state').initialize('red50', dict(repo=REPO, spec=50,
                    issues=[50], integration_branch='master', default_branch='master'), {})

    def test_legacy_restore_without_snapshot_does_not_backfill(self):
        with tempfile.TemporaryDirectory() as t:
            store = self.store(t); store.register_task('T50', dict(issue=50))
            before = store.file.read_bytes()
            restored = RunStore(store.root).load()
            self.assertNotIn('delivery', restored['tasks']['T50'])
            self.assertEqual(store.file.read_bytes(), before)

    def test_persisted_intent_update_and_reregistration_rejected(self):
        with tempfile.TemporaryDirectory() as t:
            store = self.store(t); record = dict(issue=50, delivery=intent())
            store.register_task('T50', record); before = store.file.read_bytes()
            changed = intent(); changed['expected_target'] = 'spec/35-local-library'
            with self.assertRaises(StateError): store.update_task('T50', dict(delivery=changed))
            with self.assertRaises(StateError): store.register_task('T50', dict(issue=50, delivery=changed))
            self.assertEqual(store.file.read_bytes(), before)

    def test_bound_action_cannot_take_new_payload_intent(self):
        p = dict(task_id='T50', action_id='D50', delivery=intent())
        class Store:
            def load(self):
                return dict(tasks={'T50': dict(delivery=intent())},
                    actions={'D50': dict(task_id='T50', kind='dispatch',
                    payload={k: v for k, v in p.items() if k != 'action_id'})})
        store = Store(); dispatch.bound_action(p, store)
        changed = copy.deepcopy(p); changed['delivery']['expected_target'] = 'spec/35-local-library'
        with self.assertRaisesRegex(dispatch.DispatchError, 'action_payload_changed'):
            dispatch.bound_action(changed, store)

    def test_real_collector_only_issues_read_queries(self):
        p, _ = fixture(); p.pop('delivery'); calls = []
        def run(argv, **kwargs):
            calls.append(argv)
            if argv[0] == 'herdr':
                out = json.dumps(dict(result=dict(agent=fixture()[1]['agent'])))
            elif argv[-2:] == ['rev-parse', '--show-toplevel']: out = p['cwd']
            elif argv[-2:] == ['rev-parse', 'HEAD']: out = B
            elif argv[-2:] == ['branch', '--show-current']: out = p['branch']
            elif argv[-3:] == ['status', '--porcelain=v1', '--untracked-files=all']: out = ''
            else: self.fail('unexpected external query: ' + repr(argv))
            return subprocess.CompletedProcess(argv, 0, out, '')
        with patch.object(preflight, 'package_requirements', return_value=[]):
            snap = preflight.collect(p, run=run, which=lambda name: None)
        self.assertEqual(preflight.validate_snapshot(p, snap)['status'], 'ready')
        self.assertEqual(len(calls), 5)
        self.assertFalse(any(a[0] == 'gh' for a in calls))


MODULE_PATH = ROOT / 'tools/ci/delivery_policy.py'
if MODULE_PATH.is_file():
    spec = importlib.util.spec_from_file_location('delivery_policy', MODULE_PATH)
    delivery_policy = importlib.util.module_from_spec(spec); spec.loader.exec_module(delivery_policy)
else:
    delivery_policy = None


class FuturePolicyContract(unittest.TestCase):
    """Proposed public seam; no fallback evaluator or production reimplementation."""
    def evaluate(self, record=None, live=None, accepted=None, **kw):
        return delivery_policy.evaluate(record if record is not None else intent(),
            live if live is not None else facts(), accepted if accepted is not None else policy(), **kw)

    def test_short_target_and_default_names(self):
        for name in ('master', 'main'):
            self.assertEqual(self.evaluate(intent(name), facts(name))['status'], 'pass')

    def test_bad_facts_block(self):
        variants = []
        for key, value in [('repository', 'other/repo'), ('verified_repository', False),
            ('default', None), ('branch_used', True), ('objects_available', False),
            ('default_is_ancestor', False), ('evidence_head', C), ('evidence_default', C)]:
            f = facts(); f[key] = value; variants.append(f)
        for key, value in [('name', 'main'), ('sha', C), ('source', 'origin/master'),
                           ('source', 'pr_baseRefOid')]:
            f = facts(); f['default'][key] = value; variants.append(f)
        f = facts(); f['pr']['base_ref'] = 'spec/35-local-library'; variants.append(f)
        for f in variants:
            with self.subTest(f=f): self.assertEqual(self.evaluate(live=f)['status'], 'blocked')

    def test_missing_snapshot_is_only_recoverable_not_new_registration_exemption(self):
        self.assertEqual(self.evaluate({}, phase='register')['status'], 'blocked')
        self.assertEqual(self.evaluate({}, phase='restore')['status'], 'legacy_recoverable')
        self.assertEqual(self.evaluate({}, phase='pr')['status'], 'blocked')

    def test_parallel_refresh_requires_new_round_and_evidence(self):
        old = intent(); live = facts(); live['default']['sha'] = C
        self.assertEqual(self.evaluate(old, live)['status'], 'blocked')
        refreshed = intent(); refreshed['registration_id'] = 'T50-r2'; refreshed['default']['sha'] = C
        live.update(default_is_ancestor=True, evidence_default=C)
        self.assertEqual(self.evaluate(refreshed, live)['status'], 'pass')

    def legacy(self, number):
        r = intent(); r.update(mode='legacy', registration_id='accepted-' + str(number),
            ticket_branch=BRANCHES[number], expected_target='spec/35-local-library',
            anchor=ANCHORS[number])
        f = facts(); f['pr'].update(number=number, head_ref=r['ticket_branch'],
            base_ref=r['expected_target'])
        f['continuity'] = dict(registration_id=r['registration_id'], anchor=r['anchor'],
                               head_sha=B, is_ancestor=True, authorized_sync=True)
        return r, f

    def test_exact_legacy_and_authorized_sync(self):
        for number in (45, 49):
            r, f = self.legacy(number)
            self.assertEqual(self.evaluate(r, f)['status'], 'pass')
            f['pr']['head_sha'] = C; f['continuity']['head_sha'] = C; f['evidence_head'] = C
            self.assertEqual(self.evaluate(r, f)['status'], 'pass')

    def test_legacy_misuse_blocked(self):
        for number in (45, 49):
            r, f = self.legacy(number)
            variants = []
            for key, value in [('registration_id', 'unrelated-new-task'), ('anchor', C),
                               ('repository', 'other/repo'), ('ticket_branch', 'spec/new')]:
                bad = copy.deepcopy(r); bad[key] = value; variants.append((bad, f))
            for key, value in [('number', 51), ('state', 'CLOSED'), ('state', 'MERGED'),
                ('head_ref', 'task/similar'), ('base_ref', 'spec/similar')]:
                bad = copy.deepcopy(f); bad['pr'][key] = value; variants.append((r, bad))
            for key, value in [('is_ancestor', False), ('authorized_sync', False),
                               ('registration_id', 'unrelated'), ('head_sha', C), ('anchor', C)]:
                bad = copy.deepcopy(f); bad['continuity'][key] = value; variants.append((r, bad))
            for bad_r, bad_f in variants:
                with self.subTest(number=number, r=bad_r, f=bad_f):
                    self.assertEqual(self.evaluate(bad_r, bad_f)['status'], 'blocked')

    def test_candidate_cannot_self_authorize(self):
        r, f = self.legacy(49); r['registration_id'] = 'attacker'
        candidate = policy(); candidate['legacy'][1]['registration_id'] = 'attacker'
        self.assertEqual(self.evaluate(r, f, candidate_policy=candidate)['status'], 'blocked')

    def test_collector_is_injected_readonly_and_redacts_failures(self):
        calls = []
        def query(kind, repository):
            calls.append((kind, repository))
            raise RuntimeError('https://user:SECRET@example.invalid raw stdout')
        result = delivery_policy.collect(REPO, query=query)
        self.assertEqual(result['status'], 'blocked')
        self.assertTrue(calls)
        self.assertTrue(all(kind in {'repository', 'default_ref', 'pr', 'objects', 'branch_history',
                                    'continuity'} for kind, _ in calls))
        rendered = json.dumps(result)
        for text in ('SECRET', 'https://', 'stdout', 'RuntimeError'):
            self.assertNotIn(text, rendered)

    def test_collector_mock_github_success_and_unavailable_ref(self):
        values = dict(repository=dict(repository=REPO, verified_repository=True, default_name='master'),
            default_ref=dict(name='master', sha=A, source='github_repo_ref'), pr=facts()['pr'],
            objects=dict(objects_available=True, default_is_ancestor=True,
                         evidence_head=B, evidence_default=A),
            branch_history=dict(branch_used=False), continuity=None)
        calls = []
        def query(kind, repository):
            self.assertEqual(repository, REPO); calls.append(kind)
            return copy.deepcopy(values[kind])
        result = delivery_policy.collect(REPO, query=query)
        self.assertEqual(result['status'], 'pass')
        self.assertEqual(self.evaluate(live=result['facts'])['status'], 'pass')
        self.assertIn('repository', calls); self.assertIn('default_ref', calls)
        values['default_ref'] = None
        self.assertEqual(delivery_policy.collect(REPO, query=query)['status'], 'blocked')

    def test_malformed_schema_and_missing_accepted_policy_block(self):
        for record in (None, [], {'schema': 99}, dict(intent(), policy_version=99)):
            result = delivery_policy.evaluate(record, facts(), policy())
            self.assertEqual(result['status'], 'blocked')
        self.assertEqual(delivery_policy.evaluate(intent(), facts(), None)['status'], 'blocked')

    def test_evaluator_does_not_mutate_inputs(self):
        r, f, accepted = intent(), facts(), policy(); before = copy.deepcopy((r, f, accepted))
        with patch.object(subprocess, 'run', side_effect=AssertionError('pure evaluator spawned process')):
            self.assertEqual(self.evaluate(r, f, accepted)['status'], 'pass')
        self.assertEqual((r, f, accepted), before)


if __name__ == '__main__': unittest.main()
