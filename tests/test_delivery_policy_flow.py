"""Pure Python/temporary RunStore integration; no live GitHub or project Git writes."""
import copy
import contextlib
import io
import os
import hashlib
import importlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
import delivery_policy as dp
from runtime import RunStore, StateError
import dispatch
import preflight

A, B, C, D = (x * 40 for x in 'abcd')
ACCEPTED = json.loads((ROOT / dp.POLICY_PATH).read_text())  # test fixture, NOT a deployed source


def live(head=A, default=A, pr=None):
    return dict(repository=dp.REPOSITORY, verified_repository=True,
                default=dict(name='master', sha=default, source='github_repo_ref'), pr=pr,
                source_head=head, objects_available=True, default_is_ancestor=True,
                base_is_ancestor=True, base_sha=default, branch_used=False, continuity=None)


def queries(facts):
    def query(kind, repository):
        if kind == 'repository':
            return dict(repository=dp.REPOSITORY, verified_repository=True, default_name='master')
        if kind == 'default_ref': return copy.deepcopy(facts['default'])
        if kind == 'pr': return copy.deepcopy(facts['pr'])
        if kind == 'objects':
            return {k: copy.deepcopy(v) for k, v in facts.items() if k not in {
                'repository', 'verified_repository', 'default', 'pr', 'continuity', 'branch_used'}}
        if kind == 'branch_history': return dict(branch_used=facts['branch_used'])
        if kind == 'continuity': return copy.deepcopy(facts['continuity'])
        raise AssertionError(kind)
    return query


def metadata(cwd, branch='task/50', head=A, base=A):
    return dict(issue=50, attempt='r1', head=head, base=base,
                source=dict(cwd=str(cwd), branch=branch, pane='w2:p2', terminal='term_fixture'))


def new_store(path, *, pinned=True, run_id='flow50'):
    scope = dict(repo=dp.REPOSITORY, spec=50, issues=[50],
                 integration_branch='spec/50', default_branch='master')
    if pinned: scope['delivery_policy'] = dict(schema=1, version=1)
    store = RunStore(Path(path) / 'state')
    store.initialize(run_id, scope, dict(merge_default=False, merge_spec=False))
    return store


class PlanningFlow(unittest.TestCase):
    def test_new_ticket_no_pr_dispatch_then_pr_acceptance(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp).resolve(); store = new_store(cwd)
            result = dp.plan_task(store, 'T1', metadata(cwd), query=queries(live()), accepted=ACCEPTED)
            self.assertEqual(result['status'], 'pass')
            registered = store.load()['tasks']['T1']['delivery']
            brief = cwd / 'brief.md'; brief.write_text('Work T1\nDONE')
            p = dict(task_id='T1', action_id='D1', event_id='E1', marker='DONE',
                     thread='00000000-0000-4000-8000-000000000001',
                     brief_file=str(brief), pane='w2:p2', terminal='term_fixture',
                     cwd=str(cwd), branch='task/50', head=A, write_set=['docs/a.md'], delivery=registered)
            store.accept_event(dict(id='initial', task_id='T1', attempt='r1', base=A, head=A,
                source=metadata(cwd)['source']), [dict(id='D1', task_id='T1', kind='dispatch',
                    payload={k: v for k, v in p.items() if k != 'action_id'})])
            f = live()
            snap = dict(agent=dict(pane_id='w2:p2', terminal_id='term_fixture', foreground_cwd=str(cwd),
                                  agent_status='idle'), git=dict(root=str(cwd), branch='task/50', head=A, dirty=[]),
                        tools={}, packages=[], capabilities={}, delivery_facts=f, accepted_delivery_policy=ACCEPTED)
            calls = []
            def run(argv, **kw):
                calls.append(argv)
                if 'listen.py' in ' '.join(argv): data = dict(event='E1', state='started')
                elif 'prompt' in argv: data = dict(result=dict(type='agent_prompted'))
                else: data = dict(result=dict(agent=dict(snap['agent'], agent_status='working')))
                return subprocess.CompletedProcess(argv, 0, json.dumps(data), '')
            with patch.object(dispatch, 'collect', return_value=snap):
                sent = dispatch.execute_dispatch(p, store, 'test-owner', run=run)
            self.assertEqual(sent['state'], 'started')
            self.assertEqual(sum('prompt' in c for c in calls), 1)
            observed = dict(number=50, state='OPEN', head_ref='task/50', base_ref='master', head_sha=B)
            f = live(B, pr=observed)
            next_meta = metadata(cwd, head=B); next_meta['attempt'] = 'r2'
            next_round = dp.plan_task(store, 'T2', next_meta, query=queries(f), accepted=ACCEPTED, predecessor='T1')
            self.assertEqual(next_round['status'], 'pass')
            self.assertEqual(next_round['registration']['starting_point'], A)
            self.assertEqual(next_round['registration']['fixed_head'], B)
            self.assertEqual(store.load()['tasks']['T1']['delivery'], registered)
            f.update(evidence_head=B, evidence_default=A)
            self.assertEqual(dp.evaluate(next_round['registration'], f, ACCEPTED, phase='pr')['status'], 'pass')
            f['pr']['base_ref'] = 'spec/50'
            self.assertEqual(dp.evaluate(next_round['registration'], f, ACCEPTED, phase='pr')['status'], 'blocked')

    def test_new_ticket_tip_must_equal_live_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = new_store(tmp)
            result = dp.plan_task(store, 'T1', metadata(tmp, head=B), query=queries(live(B)), accepted=ACCEPTED)
            self.assertEqual(result['status'], 'blocked')
            self.assertEqual(store.load()['tasks'], {})

    def test_parallel_b_refresh_new_round_does_not_overwrite_old_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = new_store(tmp)
            for name in ('TA', 'TB'):
                branch = 'task/' + name
                self.assertEqual(dp.plan_task(store, name, metadata(tmp, branch),
                    query=queries(live()), accepted=ACCEPTED)['status'], 'pass')
            old = copy.deepcopy(store.load()['tasks']['TB'])
            drift = live(D, C)
            self.assertEqual(dp.evaluate(old['delivery'], drift, ACCEPTED, phase='dispatch')['status'], 'blocked')
            refreshed = metadata(tmp, 'task/TB', D, C); refreshed['attempt'] = 'r2'
            result = dp.plan_task(store, 'TB2', refreshed, query=queries(drift), accepted=ACCEPTED, predecessor='TB')
            self.assertEqual(result['status'], 'pass')
            state = store.load()
            self.assertEqual(state['tasks']['TB'], old)
            self.assertEqual(state['tasks']['TB2']['delivery']['default']['sha'], C)
            self.assertEqual(state['tasks']['TB2']['delivery']['starting_point'], A)
            self.assertEqual(state['tasks']['TB2']['delivery']['origin_registration_id'], 'flow50/TB')
            with self.assertRaises(StateError):
                store.register_task('TB', state['tasks']['TB2'])

    def test_unpinned_historical_run_not_upgraded_for_new_ticket(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = new_store(tmp, pinned=False); before = store.file.read_bytes()
            with self.assertRaisesRegex(ValueError, 'planning_scope_not_pinned'):
                dp.plan_task(store, 'T1', metadata(tmp), query=queries(live()), accepted=ACCEPTED)
            self.assertEqual(store.file.read_bytes(), before)

    def test_new_mode_missing_persisted_snapshot_is_blocked(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = new_store(tmp); store.register_task('T1', metadata(tmp))
            with self.assertRaisesRegex(ValueError, 'new_task_snapshot_required'):
                dp.bind_task(store.load(), 'T1', {})

    def test_subject_binding_does_not_use_actor_delivery(self):
        subject = dict(head=C, base=A, source=dict(cwd='/tmp/subject', branch='task/subject'),
                       delivery=dict(subject='fixed'))
        state = dict(tasks={'AUDIT': {}, 'SUBJECT': subject}, scope=dict(delivery_policy={'version': 1}))
        payload = dict(subject_task_id='SUBJECT', subject=dict(head=C, base=A, cwd='/tmp/subject'),
                       subject_delivery=subject['delivery'])
        self.assertEqual(dp.bind_task(state, 'AUDIT', payload, subject=True), subject['delivery'])
        bad = dict(payload, subject_delivery=dict(actor='B'))
        with self.assertRaises(ValueError): dp.bind_task(state, 'AUDIT', bad, subject=True)
        for key, value in [('head', B), ('base', B), ('cwd', '/tmp/actor')]:
            bad = copy.deepcopy(payload); bad['subject'][key] = value
            with self.assertRaises(ValueError): dp.bind_task(state, 'AUDIT', bad, subject=True)


class LegacyFlow(unittest.TestCase):
    def setup_old(self, tmp, number=45):
        entry = next(e for e in ACCEPTED['legacy'] if e['pr'] == number)
        run_id, task_id = entry['registration_id'].split('/')
        store = new_store(tmp, pinned=False, run_id=run_id)
        meta = metadata(tmp, entry['head_ref'], B)
        meta['pr'] = number
        store.register_task(task_id, meta)
        return store, task_id, entry

    def test_exact_legacy_view_no_backfill_and_authorized_round_continues(self):
        with tempfile.TemporaryDirectory() as tmp:
            store, task_id, e = self.setup_old(tmp)
            before = store.file.read_bytes(); f = live(B, C)
            f.update(pr=dict(number=45, state='OPEN', head_ref=e['head_ref'], base_ref=e['base_ref'], head_sha=B),
                     default_is_ancestor=False, base_sha=A, evidence_head=B, evidence_default=A,
                     continuity=dict(registration_id=e['registration_id'], anchor=e['anchor'], head_sha=B,
                                     is_ancestor=True, authorized_sync=True))
            view = dp.legacy_view(store.load(), task_id, ACCEPTED, f['default'])
            self.assertEqual(dp.evaluate(view, f, ACCEPTED, phase='dispatch')['status'], 'pass')
            self.assertEqual(dp.evaluate(view, f, ACCEPTED, phase='pr')['status'], 'pass')
            self.assertEqual(store.file.read_bytes(), before)
            self.assertIsNone(dp.legacy_view(store.load(), 'UNKNOWN', ACCEPTED, f['default']))
            # Resume the exact old task through the real durable dispatcher;
            # agents/listener are mocked and no legacy snapshot is backfilled.
            original_task = copy.deepcopy(store.load()['tasks'][task_id])
            cwd = original_task['source']['cwd']; brief = Path(tmp) / 'legacy.md'
            brief.write_text('Continue already authorized round.\nLEGACY-DONE')
            p = dict(task_id=task_id, action_id='LEGACY-D', event_id='LEGACY-E', marker='LEGACY-DONE',
                thread='00000000-0000-4000-8000-000000000001', brief_file=str(brief),
                pane='w2:p2', terminal='term_fixture', cwd=cwd, branch=e['head_ref'],
                head=B, write_set=['docs/a.md'])
            event = dict(id='legacy-receipt', task_id=task_id,
                **{key: original_task[key] for key in ('attempt','base','head','source')})
            store.accept_event(event, [dict(id='LEGACY-D', task_id=task_id, kind='dispatch',
                payload={key:value for key,value in p.items() if key!='action_id'})])
            agent = dict(pane_id='w2:p2', terminal_id='term_fixture', foreground_cwd=cwd, agent_status='idle')
            snapshot = dict(agent=agent, git=dict(root=cwd, branch=e['head_ref'], head=B, dirty=[]),
                tools={},packages=[],capabilities={},resolved_delivery=view,delivery_facts=f,
                accepted_delivery_policy=ACCEPTED)
            calls=[]
            def run(argv, **kw):
                calls.append(argv)
                if 'listen.py' in ' '.join(argv): data=dict(event='LEGACY-E',state='started')
                elif 'prompt' in argv: data=dict(result=dict(type='agent_prompted'))
                else: data=dict(result=dict(agent=dict(agent,agent_status='working')))
                return subprocess.CompletedProcess(argv,0,json.dumps(data),'')
            with patch.object(dispatch,'collect',return_value=snapshot):
                sent=dispatch.execute_dispatch(p,store,'legacy-owner',run=run)
            self.assertEqual(sent['state'],'started')
            self.assertEqual(sum('prompt' in c for c in calls),1)
            self.assertEqual(store.load()['tasks'][task_id],original_task)
            self.assertNotIn('delivery',store.load()['tasks'][task_id])
            # Accepted routing does not authorize a merge or sync operation.
            self.assertFalse(store.load()['authorization']['merge_default'])

    def test_third_task_cannot_copy_accepted_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            store, task_id, entry = self.setup_old(tmp)
            f = live(B)
            view = dp.legacy_view(store.load(), task_id, ACCEPTED, f['default'])
            impostor = metadata(tmp, entry['head_ref'], B); impostor.update(pr=45, delivery=view)
            store.register_task('UNKNOWN', impostor)
            self.assertIsNone(dp.resolve_registration(store.load(), 'UNKNOWN', ACCEPTED, f['default']))
            self.assertIsNotNone(dp.resolve_registration(store.load(), task_id, ACCEPTED, f['default']))
            with self.assertRaisesRegex(ValueError, 'predecessor_intent_changed'):
                dp.plan_task(store, 'THIRD', metadata(tmp, entry['head_ref'], B), query=queries(f),
                             accepted=ACCEPTED, predecessor='UNKNOWN')

    def test_legacy_new_sha_needs_new_round_and_evidence(self):
        with tempfile.TemporaryDirectory() as tmp:
            store, task_id, e = self.setup_old(tmp, 49)
            f = live(D, C)
            f.update(default_is_ancestor=False, base_sha=A,
                pr=dict(number=49, state='OPEN', head_ref=e['head_ref'], base_ref=e['base_ref'], head_sha=D),
                continuity=dict(registration_id=e['registration_id'], anchor=e['anchor'], head_sha=D,
                                is_ancestor=True, authorized_sync=True))
            old = dp.legacy_view(store.load(), task_id, ACCEPTED, f['default'])
            self.assertEqual(dp.evaluate(old, f, ACCEPTED, phase='dispatch')['status'], 'blocked')
            meta = metadata(tmp, e['head_ref'], D, A); meta.update(pr=49, attempt='r2')
            result = dp.plan_task(store, 'NEXT', meta, query=queries(f), accepted=ACCEPTED, predecessor=task_id)
            self.assertEqual(result['status'], 'pass')
            self.assertNotIn('delivery', store.load()['tasks'][task_id])
            self.assertEqual(dp.evaluate(result['registration'], f, ACCEPTED)['status'], 'blocked')
            f.update(evidence_head=D, evidence_default=A)
            self.assertEqual(dp.evaluate(result['registration'], f, ACCEPTED)['status'], 'pass')

    def test_ci_projection_does_not_claim_local_task_or_review_assurance(self):
        e = ACCEPTED['legacy'][0]; f = live(B, C)
        f.update(default_is_ancestor=False,
            pr=dict(number=e['pr'], state='OPEN', head_ref=e['head_ref'], base_ref=e['base_ref'], head_sha=B),
            continuity=dict(registration_id=e['registration_id'], anchor=e['anchor'], head_sha=B,
                            is_ancestor=True, authorized_sync=True))
        result = dp.evaluate(None, f, ACCEPTED, phase='routing')
        self.assertEqual(result['status'], 'pass'); self.assertEqual(result['assurance'], 'routing')
        f['continuity']['is_ancestor'] = False
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'blocked')
        f['continuity']['is_ancestor'] = True; f['pr']['number'] = 51
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'blocked')

    def test_legacy_target_ancestry_is_independent_of_default(self):
        e = ACCEPTED['legacy'][1]; f = live(B, C)
        f.update(default_is_ancestor=False,
            pr=dict(number=e['pr'], state='OPEN', head_ref=e['head_ref'], base_ref=e['base_ref'], head_sha=B),
            continuity=dict(registration_id=e['registration_id'], anchor=e['anchor'], head_sha=B,
                            is_ancestor=True, authorized_sync=True))
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'pass')
        f['base_is_ancestor'] = False
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'blocked')


class Receipts(unittest.TestCase):
    def test_root_reads_pinned_report_not_ci_source_binding(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = Path(tmp).resolve(); folder = cwd / '.koe-evidence'; folder.mkdir()
            task = metadata(cwd, head=B); task.update(pr=50)
            report = folder / 'root.json'
            report.write_text(json.dumps(dict(verification=dict(head=B, base=A, pr=50, attempt='r1',
                                                              verdict='PASS', unresolved=[]))))
            task['reports'] = [dict(path='.koe-evidence/root.json', sha256=hashlib.sha256(report.read_bytes()).hexdigest())]
            self.assertEqual(dp.verification_bindings(task, 'T1'), dict(evidence_head=B, evidence_default=A))
            report.write_text('{}')
            self.assertEqual(dp.verification_bindings(task, 'T1'), {})
            task['reports'] = [dict(path='../untrusted.json', sha256='bad')]
            self.assertEqual(dp.verification_bindings(task, 'T1'), {})

    def test_malformed_values_block_without_exceptions_or_raw_text(self):
        f = live(B); f['pr'] = dict(number=50, state='OPEN', head_ref='task/50', base_ref='master', head_sha=B)
        record = dp.route_registration(f, ACCEPTED)
        for key in ('mode', 'default', 'policy_version', 'fixed_head', 'expected_target'):
            for value in ([], {}, None, 'https://user:SECRET@invalid'):
                r = copy.deepcopy(record); r[key] = value
                result = dp.evaluate(r, f, ACCEPTED)
                self.assertEqual(result['status'], 'blocked')
                self.assertNotIn('SECRET', json.dumps(result))
        for key in ('default', 'pr', 'source_head'):
            for value in ([], ['SECRET'], 'https://user:SECRET@invalid'):
                bad = copy.deepcopy(f); bad[key] = value
                result = dp.evaluate(record, bad, ACCEPTED)
                self.assertEqual(result['status'], 'blocked')
                self.assertNotIn('SECRET', json.dumps(result))

    def test_routing_does_not_need_private_receipts_but_root_does(self):
        f = live(B); f['pr'] = dict(number=50, state='OPEN', head_ref='task/50', base_ref='master', head_sha=B)
        record = dp.route_registration(f, ACCEPTED)
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'pass')
        self.assertEqual(dp.evaluate(record, f, ACCEPTED, phase='pr')['status'], 'blocked')
        f.update(evidence_head=B, evidence_default=A)
        self.assertEqual(dp.evaluate(record, f, ACCEPTED, phase='pr')['status'], 'pass')


class WorkflowLoader(unittest.TestCase):
    def loader(self, tmp, *, deployed=False, failed=False, no_pr=False):
        workflow = json.loads((ROOT / '.github/workflows/koe-delegator.yml').read_text())
        self.assertEqual(workflow['permissions'], {'contents': 'read'})
        self.assertEqual(workflow['jobs']['inspect']['permissions'], {'contents': 'read', 'pull-requests': 'read'})
        steps = workflow['jobs']['inspect']['steps']
        step = next(s for s in steps if s.get('id') == 'delivery-routing')
        self.assertEqual(step['if'], 'always()'); self.assertNotIn('continue-on-error', step)
        self.assertFalse(any('delivery' in name for name in workflow['jobs']))
        code = step['run'].split("<<'LOADER'\n", 1)[1].rsplit('\nLOADER', 1)[0]
        event = Path(tmp) / 'event.json'
        event.write_text(json.dumps({} if no_pr else dict(number=50,
            pull_request=dict(head=dict(sha=B), base=dict(ref='master')))))
        commands = []; env = dict(GITHUB_WORKSPACE=str(tmp), RUNNER_TEMP=str(tmp),
            GITHUB_EVENT_PATH=str(event), GITHUB_REPOSITORY=dp.REPOSITORY,
            GH_TOKEN='synthetic-read-only', GITHUB_STEP_SUMMARY=str(Path(tmp) / 'summary.md'))
        def run(argv, **kwargs):
            commands.append(argv)
            if failed: raise subprocess.TimeoutExpired('tool', 30)
            if argv[0] == 'gh':
                self.assertEqual(argv[1:4], ['api', '--method', 'GET'])
                path = argv[-1]
                if '/git/ref/' in path: value = dict(object=dict(sha=A))
                elif '/pulls/' in path:
                    value = dict(head=dict(sha=B, repo=dict(id=dp.REPOSITORY_ID)),
                                 base=dict(ref='master', repo=dict(id=dp.REPOSITORY_ID)))
                else:
                    value = dict(id=dp.REPOSITORY_ID, node_id=dp.NODE_ID,
                                 full_name=dp.REPOSITORY, default_branch='master')
                stdout = json.dumps(value)
            elif argv[0] == 'git':
                command = argv[3]
                if command == 'remote': stdout = 'https://github.com/anzchy/koe.git'
                elif command == 'fetch':
                    self.assertEqual(set(argv[6:]), {A, B})
                    self.assertIn('GIT_CONFIG_VALUE_0', kwargs['env'])
                    stdout = ''
                elif command == 'ls-tree': stdout = dp.RUNNER_PATH + '\n' + dp.POLICY_PATH if deployed else ''
                elif command == 'show': stdout = (ROOT / dp.RUNNER_PATH).read_text()
                else: self.fail('unexpected loader Git command')
            else:
                self.assertEqual(argv[1:3], ['-I', '-B'])
                self.assertNotEqual(Path(argv[3]).resolve(), ROOT / dp.RUNNER_PATH)
                stdout = json.dumps(dp.receipt('pass', assurance='routing', formal=True, source_head=B))
            return subprocess.CompletedProcess(argv, 0, stdout, '')
        with patch.dict(os.environ, env), patch.object(subprocess, 'run', side_effect=run), \
                contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaises(SystemExit) as exit_info:
                exec(compile(code, '<reviewed-workflow-loader>', 'exec'), {'__name__': '__main__'})
        result = json.loads((Path(tmp) / 'koe-delivery-routing.json').read_text())
        return result, exit_info.exception.code, commands

    def test_bootstrap_loader_is_explicit_non_gate_and_prepares_objects(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, code, calls = self.loader(tmp)
            self.assertEqual(code, 0); self.assertEqual(result['status'], 'bootstrap_required')
            self.assertFalse(result['formal']); self.assertEqual(result['source_head'], B)
            self.assertFalse(any('runner.py' in ' '.join(c) for c in calls))

    def test_deployed_loader_runs_accepted_blob_in_isolated_python(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, code, calls = self.loader(tmp, deployed=True)
            self.assertEqual(code, 0); self.assertEqual(result['status'], 'pass')
            self.assertEqual(result['assurance'], 'routing')
            self.assertTrue(any('runner.py' in ' '.join(c) for c in calls))

    def test_setup_failure_is_nonzero_blocked_not_hidden(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, code, calls = self.loader(tmp, failed=True)
            self.assertEqual(code, 1); self.assertEqual(result['status'], 'blocked')
            self.assertNotIn('TimeoutExpired', json.dumps(result))

    def test_push_event_cannot_generate_pr_routing_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, code, calls = self.loader(tmp, no_pr=True)
            self.assertEqual(code, 0); self.assertEqual(result['status'], 'not_applicable')
            self.assertFalse(result['formal']); self.assertEqual(calls, [])


if __name__ == '__main__': unittest.main()
