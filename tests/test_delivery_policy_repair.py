"""DP50-F1/F2/F3 RED: real Git + RunStore flow, injected external reads only.

No alternate evaluator, expectedFailure, skip, production patch, or private mirror.
Git writes/pushes target only repositories created in our TemporaryDirectory.
SCENARIOS contains synthetic observations for an optional evidence runner.
"""
import contextlib
import copy
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
import preflight
import dispatch
from runtime import RunStore, StateError

dp = preflight.delivery
REAL_RUN = subprocess.run
SCENARIOS = []
THREAD = '00000000-0000-4000-8000-000000000001'


class Scenario:
    """A real local ticket, isolated origin, durable tasks, and read-only API mock."""
    def __init__(self, label):
        self.tmp = tempfile.TemporaryDirectory(prefix='delivery50-repair-')
        self.root = Path(self.tmp.name).resolve()
        self.repo = self.root / 'repo'; self.repo.mkdir()
        self.origin = self.root / 'origin.git'
        self.env = dict({k:v for k,v in os.environ.items() if not k.startswith('GIT_')},
                        GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
                        GIT_TERMINAL_PROMPT='0', GIT_MERGE_AUTOEDIT='no', PYTHONDONTWRITEBYTECODE='1')
        self.trace = dict(label=label, events=[], not_reached=[], prompts=[], query_kinds=[])
        SCENARIOS.append(self.trace)
        self.open_pr = False; self.actor_override = {}; self.agent_status = 'idle'
        self.call_git(self.root, 'init', '--bare', '--initial-branch=master', str(self.origin))
        self.git('init', '-b', 'master')
        for name in (dp.RUNNER_PATH, dp.POLICY_PATH):
            target = self.repo / name; target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes((ROOT / name).read_bytes())
        (self.repo / '.gitignore').write_text('.koe-evidence/\n')
        (self.repo / 'file.txt').write_text('M0 initial\n')
        self.m0 = self.commit('M0 accepted fixture')
        self.git('remote', 'add', 'origin', str(self.origin))
        self.git('push', 'origin', 'master')
        self.git('checkout', '-b', 'task/B')
        self.store = RunStore(self.root / 'state')
        self.store.initialize('repair50', dict(repo=dp.REPOSITORY, spec=50, issues=[52, 53],
            integration_branch='spec/50', default_branch='master', delivery_policy=dict(schema=1, version=1)),
            dict(merge_spec=False, merge_default=False))
        initial = self.register('B0', self.m0)
        assert initial['status'] == 'pass', 'fixture initial planning must succeed: ' + repr(initial)
        self.trace['m0'] = self.m0

    def close(self): self.tmp.cleanup()

    def call_git(self, directory, *args, check=True):
        result = REAL_RUN(['git', '-C', str(directory), '-c', 'user.name=Fixture',
            '-c', 'user.email=fixture@example.invalid', *args], text=True, capture_output=True, env=self.env)
        if check and result.returncode:
            raise AssertionError('temporary Git setup failed: ' + repr(args) + '\n' + result.stderr)
        return result

    def git(self, *args, check=True): return self.call_git(self.repo, *args, check=check)
    def head(self): return self.git('rev-parse', 'HEAD').stdout.strip()
    def remote_tip(self, branch):
        result = self.call_git(self.origin, 'rev-parse', '--verify', 'refs/heads/' + branch, check=False)
        return result.stdout.strip() if result.returncode == 0 else None
    def live(self): return self.remote_tip('master')
    def commit(self, message):
        self.git('add', '--all'); self.git('commit', '-m', message)
        return self.head()

    def observe(self, stage, result):
        self.trace['events'].append(dict(stage=stage, local_head=self.head(), live_default=self.live(),
            published_head=self.remote_tip('task/B'), result=copy.deepcopy(result)))
        return result

    def pr(self):
        return dict(number=52, state='open', draft=True, merged_at=None,
            head=dict(ref='task/B', sha=self.remote_tip('task/B'), repo=dict(id=dp.REPOSITORY_ID)),
            base=dict(ref='master', repo=dict(id=dp.REPOSITORY_ID)))

    def run(self, argv, **kwargs):
        """Production IO injection: never execute GH, listener, herdr, or Git writes."""
        if argv[0] == 'gh':
            assert argv[1:4] == ['api', '--method', 'GET']
            path = argv[-1]; self.trace['query_kinds'].append('github_get')
            if path == 'repos/' + dp.REPOSITORY:
                value = dict(id=dp.REPOSITORY_ID, node_id=dp.NODE_ID,
                             full_name=dp.REPOSITORY, default_branch='master')
            elif '/git/ref/heads/' in path:
                name = unquote(path.split('/git/ref/heads/', 1)[1]); assert name == 'master'
                value = dict(ref='refs/heads/master', object=dict(type='commit', sha=self.live()))
            elif '/pulls?' in path:
                value = [[] if 'state=closed' in path or not self.open_pr else [self.pr()]]
            elif path.endswith('/pulls/52'):
                assert self.open_pr; value = self.pr()
            else: raise AssertionError('unexpected read query: ' + path)
            return subprocess.CompletedProcess(argv, 0, json.dumps(value), '')
        if argv[0] == 'git':
            assert argv[1] == '-C' and Path(argv[2]).resolve() == self.repo
            command = argv[3]
            assert command in {'rev-parse', 'branch', 'status', 'cat-file', 'merge-base', 'show', 'ls-tree'}
            if command == 'branch': assert argv[4:] == ['--show-current']
            self.trace['query_kinds'].append('git_' + command)
            options = dict(text=True, capture_output=True)
            options.update(kwargs)
            options['env'] = dict(self.env, GIT_OPTIONAL_LOCKS='0')
            return REAL_RUN(argv, **options)
        if argv[0] == sys.executable and len(argv) > 2 and Path(argv[2]).name == 'listen.py':
            event = argv[argv.index('--event') + 1]
            self.trace['query_kinds'].append('mock_listener')
            return subprocess.CompletedProcess(argv, 0, json.dumps(dict(event=event, state='started')), '')
        if argv[0] == 'herdr':
            if 'prompt' in argv:
                self.trace['prompts'].append(argv[-1]); self.agent_status = 'working'
                value = dict(result=dict(type='agent_prompted'))
            else:
                agent = dict(pane_id='w2:p2', terminal_id='term_fixture', foreground_cwd=str(self.repo),
                             agent_status=self.agent_status)
                agent.update(self.actor_override)
                value = dict(result=dict(agent=agent))
            return subprocess.CompletedProcess(argv, 0, json.dumps(value), '')
        raise AssertionError('unapproved external command: ' + repr(argv))

    def register(self, task, head, predecessor=None, *, with_pr=True, issue=52, branch='task/B'):
        metadata = dict(issue=issue, attempt=task, head=head, base=self.live(),
            source=dict(cwd=str(self.repo), branch=branch))
        if with_pr and self.open_pr: metadata['pr'] = 52
        payload = dict(task_id=task, metadata=metadata)
        if predecessor is not None: payload['predecessor'] = predecessor
        try:
            result = preflight.register_plan(payload, self.store, run=self.run)
        except ValueError as error:
            code = str(error) if str(error) in {'predecessor_unavailable', 'predecessor_intent_changed'} else 'other_schema_error'
            self.observe('register-' + task, dict(raised='ValueError', code=code))
            raise
        return self.observe('register-' + task, result)

    def publish(self):
        self.git('push', 'origin', 'HEAD:refs/heads/task/B'); self.open_pr = True
        self.observe('publish-to-temporary-origin', dict(head=self.head()))

    def b1(self):
        (self.repo / 'file.txt').write_text('B1 change\n'); self.b1_sha = self.commit('B1')
        self.publish(); result = self.register('B1', self.b1_sha, 'B0')
        assert result['status'] == 'pass', 'fixture published B1 planning must succeed'
        return self.b1_sha

    def advance_default(self):
        self.git('checkout', 'master'); (self.repo / 'file.txt').write_text('A M1 change\n')
        self.m1 = self.commit('A merged M1'); self.git('push', 'origin', 'master')
        self.git('checkout', 'task/B')
        self.observe('default-advanced', dict(default=self.m1))
        return self.m1

    def conflict(self):
        result = self.git('merge', '--no-edit', 'master', check=False)
        paths = self.git('diff', '--name-only', '--diff-filter=U').stdout.splitlines()
        assert result.returncode == 1 and paths == ['file.txt'], 'fixture must have a real content conflict'
        assert self.git('rev-parse', 'MERGE_HEAD').stdout.strip() == self.m1
        self.observe('real-conflict', dict(exit_code=result.returncode, unmerged=paths))

    def resolve(self):
        (self.repo / 'file.txt').write_text('B and A resolved\n')
        self.b2 = self.commit('B2 conflict resolution')
        assert self.git('show', '-s', '--format=%P', self.b2).stdout.split() == [self.b1_sha, self.m1]
        self.observe('local-B2-not-published', dict(head=self.b2))
        return self.b2

    def synced(self):
        self.b1(); self.advance_default(); self.conflict(); self.resolve()
        self.publish(); result = self.register('B2', self.b2, 'B1')
        assert result['status'] == 'pass', 'fixture synced/published B2 planning must succeed'
        return self.b2

    def collect(self, head=None, *, with_pr=True):
        adapter = dp.GitHubQuery(self.repo, dp.REPOSITORY, branch='task/B', head=head or self.head(),
                                pr=52 if with_pr else None, run=self.run)
        return self.observe('real-policy-collector', dp.collect(dp.REPOSITORY, query=adapter))

    def work(self, task, *, allowed=(), suffix='WORK'):
        self.agent_status = 'idle'
        meta = self.store.load()['tasks'][task]
        action = task + '-' + suffix
        brief = self.root / (action + '.md')
        brief.write_text('Continue this ticket at its fixed local HEAD.\nResolve only file.txt if conflicted.\nDONE')
        p = dict(task_id=task, action_id=action, event_id=action + '-E', marker='DONE', thread=THREAD,
                 brief_file=str(brief), pane='w2:p2', terminal='term_fixture', cwd=str(self.repo),
                 branch='task/B', head=meta['head'], write_set=['file.txt'], allowed_dirty=list(allowed),
                 delivery=meta['delivery'])
        if self.open_pr: p['pr'] = 52
        self.store.accept_event(dict(id=action + '-receipt', task_id=task,
            **{key: meta[key] for key in ('attempt','base','head','source')}),
            [dict(id=action, task_id=task, kind='dispatch', payload={k:v for k,v in p.items() if k!='action_id'})])
        preview = preflight.collect(p, run=self.run, which=lambda _: None)
        self.observe('preflight-' + action, dict(snapshot=preview, decision=preflight.validate_snapshot(p, preview)))
        out = dispatch.execute_dispatch(p, self.store, 'fixture-owner', run=self.run, which=lambda _: None)
        return self.observe('dispatch-' + action, out)

    def root_check(self, task, phase):
        return self.observe('root-' + phase + '-' + task,
                            dp.check_root(self.store, task, cwd=self.repo, phase=phase, run=self.run))

    def verification(self, task):
        meta = self.store.load()['tasks'][task]
        file = self.repo / '.koe-evidence' / (task + '.json'); file.parent.mkdir(exist_ok=True)
        file.write_text(json.dumps(dict(verification=dict(verdict='PASS', unresolved=[], pr=52,
            attempt=meta['attempt'], head=meta['head'], base=meta['base']))))
        self.store.update_task(task, dict(reports=[dict(path=str(file.relative_to(self.repo)),
            sha256=hashlib.sha256(file.read_bytes()).hexdigest())]))

    def routing(self):
        event = dict(number=52, pull_request=dict(head=dict(sha=self.remote_tip('task/B')), base=dict(ref='master')))
        return self.observe('ci-routing', dp.ci_check(self.repo, event, run=self.run))

    def cli_check(self, task, phase):
        # Only subprocess IO is injected; main/check_root/evaluate remain real.
        with patch.object(subprocess, 'run', side_effect=self.run), contextlib.redirect_stdout(io.StringIO()) as stdout:
            code = dp.main(['--cwd', str(self.repo), '--store', str(self.store.root), '--task', task, '--phase', phase])
        return self.observe('cli-' + phase, dict(exit_code=code, receipt=json.loads(stdout.getvalue())))

    def external_commit(self, branch):
        """A separate local writer advances origin; this checkout does not fetch it."""
        other = self.root / ('external-' + branch.replace('/', '-'))
        self.call_git(self.root, 'clone', str(self.origin), str(other))
        self.call_git(other, 'checkout', branch)
        (other / 'external.txt').write_text('remote-only object\n')
        self.call_git(other, 'add', '.'); self.call_git(other, 'commit', '-m', 'external advance')
        self.call_git(other, 'push', 'origin', branch)
        return self.remote_tip(branch)


class RepairFlow(unittest.TestCase):
    def scenario(self, label=''):
        s = Scenario(self.id() + '/' + label); self.addCleanup(s.close)
        return s

    def test_dp50_f1_sync_and_conflict_repair_can_start_before_absorbing_default(self):
        s = self.scenario(); b1 = s.b1(); s.advance_default()
        original = copy.deepcopy(s.store.load()['tasks']['B1'])
        predecessor = 'B1'
        for stage in ('sync', 'conflict'):
            if stage == 'conflict': s.conflict()
            task = 'REPAIR-' + stage
            result = s.register(task, b1, predecessor)
            with self.subTest(stage=stage, contract='register_repair'):
                self.assertEqual(result['status'], 'pass', json.dumps(result))
            if result['status'] == 'pass':
                predecessor = task
                r = s.store.load()['tasks'][task]['delivery']
                self.assertEqual(r['default']['sha'], s.m1)
                self.assertEqual(r['fixed_head'], b1)
                out = s.work(task, allowed=['file.txt'] if stage == 'conflict' else [])
                with self.subTest(stage=stage, contract='work_dispatch'):
                    self.assertEqual(out['state'], 'started', json.dumps(out))
                with self.subTest(stage=stage, contract='pending_sync_label'):
                    self.assertIs(result.get('pending_sync'), True)
                s.verification(task)  # Fresh bindings must not excuse an unsynced published source.
                self.assertEqual(s.root_check(task, 'pr')['status'], 'blocked')
            else:
                s.trace['not_reached'].append(stage + ': work dispatch/pending_sync/new-round final gate depend on registration')
            self.assertEqual(s.routing()['status'], 'blocked')
            self.assertEqual(s.store.load()['tasks']['B1'], original)

    def test_dp50_f2_local_work_head_and_observed_draft_source_are_distinct(self):
        s = self.scenario(); s.b1(); s.advance_default(); s.conflict(); s.resolve()
        for revision in ('B2', 'B3'):
            if revision == 'B3':
                s.publish(); self.assertEqual(s.register('B2', s.b2, 'B1')['status'], 'pass')
                (s.repo / 'file.txt').write_text('B3 local follow-up\n'); s.commit('B3 local repair')
            local, published = s.head(), s.remote_tip('task/B')
            self.assertNotEqual(local, published)
            self.assertEqual(s.git('merge-base', '--is-ancestor', published, local, check=False).returncode, 0)
            predecessor = 'B1' if revision == 'B2' else 'B2'
            for explicit_pr in (True, False):
                case = revision + ('-explicit' if explicit_pr else '-discover')
                collected = s.collect(local, with_pr=explicit_pr)
                with self.subTest(case=case, contract='collector_work_head'):
                    self.assertEqual(collected['status'], 'pass', json.dumps(collected))
                    self.assertEqual(collected['facts'].get('local_head'), local)
                    self.assertEqual(collected['facts']['pr']['head_sha'], published)
                registered = s.register(case, local, predecessor, with_pr=explicit_pr)
                with self.subTest(case=case, contract='register_unpublished_round'):
                    self.assertEqual(registered['status'], 'pass', json.dumps(registered))
                if registered['status'] == 'pass':
                    self.assertEqual(s.store.load()['tasks'][case]['delivery']['fixed_head'], local)
                    out = s.work(case)
                    with self.subTest(case=case, contract='work_dispatch'):
                        self.assertEqual(out['state'], 'started', json.dumps(out))
                    # Even a report for local HEAD cannot turn an old published head into it.
                    if not explicit_pr:s.store.update_task(case, dict(pr=52))
                    s.verification(case)
                    self.assertEqual(s.root_check(case, 'pr')['status'], 'blocked')
                else:
                    s.trace['not_reached'].append(case + ': work dispatch/final unpublished gate depend on registration')
            routing = s.routing()
            self.assertEqual(routing['source_head'], published)
            self.assertNotEqual(routing['source_head'], local)
            self.assertEqual(routing['status'], 'blocked' if revision == 'B2' else 'pass')

    def test_dp50_f3_root_and_cli_receipts_identify_work_versus_final_phase(self):
        s = self.scenario(); s.synced()
        work = s.root_check('B2', 'dispatch')
        self.assertEqual(work['status'], 'pass')
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'blocked')
        s.verification('B2'); final = s.root_check('B2', 'pr')
        self.assertEqual(final['status'], 'pass')
        with self.subTest(contract='non_interchangeable_receipts'):
            self.assertNotEqual(work, final)
        for phase, result in (('dispatch', work), ('pr', final)):
            with self.subTest(phase=phase, contract='root_phase_tag'):
                self.assertEqual(result.get('phase'), phase)
            output = s.cli_check('B2', phase)
            self.assertEqual(output['exit_code'], 0)
            with self.subTest(phase=phase, contract='cli_phase_tag'):
                self.assertEqual(output['receipt'].get('phase'), phase)

    def test_old_snapshot_remains_blocked_after_default_moves(self):
        s = self.scenario(); s.b1(); s.advance_default()
        before = copy.deepcopy(s.store.load()['tasks']['B1'])
        out = s.work('B1')
        self.assertEqual(out['state'], 'blocked')
        self.assertIn('default_snapshot_changed', out['preflight']['issues'])
        self.assertEqual(s.trace['prompts'], [])
        self.assertEqual(s.root_check('B1', 'pr')['status'], 'blocked')
        self.assertEqual(s.store.load()['tasks']['B1'], before)

    def test_new_ticket_still_requires_tip_equal_live_default(self):
        s = self.scenario(); b1 = s.b1()
        result = s.register('UNRELATED-NEW', b1)
        self.assertEqual(result['status'], 'blocked')
        self.assertIn('new_ticket_not_at_default_tip', result['issues'])
        self.assertNotIn('UNRELATED-NEW', s.store.load()['tasks'])

    def test_missing_cross_ticket_and_forged_predecessors_are_rejected(self):
        s = self.scenario()
        s.git('branch', 'task/A', s.m0)
        self.assertEqual(s.register('A0', s.m0, issue=53, branch='task/A')['status'], 'pass')
        b1 = s.b1()
        for predecessor in ('MISSING', 'A0'):
            before = s.store.file.read_bytes()
            with self.subTest(predecessor=predecessor):
                with self.assertRaisesRegex(ValueError, 'predecessor_unavailable'):
                    s.register('INVALID-' + predecessor, b1, predecessor)
            self.assertEqual(s.store.file.read_bytes(), before)
        fake = copy.deepcopy(s.store.load()['tasks']['B1'])
        s.store.register_task('FORGED', fake)
        with self.assertRaisesRegex(ValueError, 'predecessor_intent_changed'):
            s.register('INVALID-FORGED', b1, 'FORGED')

    def test_actor_identity_and_local_head_drift_still_block_dispatch(self):
        s = self.scenario(); s.b1()
        s.actor_override = dict(pane_id='w9:p9')
        pane = s.work('B1', suffix='BAD-PANE')
        self.assertEqual(pane['state'], 'blocked'); self.assertIn('pane_mismatch', pane['preflight']['issues'])
        s.actor_override = {}
        (s.repo / 'file.txt').write_text('local actor advanced\n'); s.commit('actor HEAD drift')
        head = s.work('B1', suffix='BAD-HEAD')
        self.assertEqual(head['state'], 'blocked'); self.assertIn('head_mismatch', head['preflight']['issues'])
        self.assertEqual(s.trace['prompts'], [])

    def test_remote_only_objects_are_not_fetched_or_promoted_to_local_work(self):
        for branch in ('task/B', 'master'):
            with self.subTest(remote_branch=branch):
                s = self.scenario(branch); s.synced()
                remote = s.external_commit(branch)
                self.assertNotEqual(s.git('cat-file', '-e', remote + '^{commit}', check=False).returncode, 0)
                self.assertEqual(s.call_git(s.origin, 'cat-file', '-e', remote + '^{commit}').returncode, 0)
                before = s.store.file.read_bytes()
                result = s.register('REMOTE-ONLY', s.head(), 'B2')
                self.assertEqual(result['status'], 'blocked')
                self.assertEqual(s.store.file.read_bytes(), before)
                self.assertNotIn('git_fetch', s.trace['query_kinds'])

    def test_known_remote_rewrite_is_not_treated_as_local_ahead(self):
        s = self.scenario(); s.synced()
        (s.repo / 'file.txt').write_text('B3 local change\n'); local = s.commit('B3')
        s.git('checkout', '-b', 'external-rewrite', s.m0)
        (s.repo / 'file.txt').write_text('unrelated remote history\n'); rewrite = s.commit('rewrite')
        s.git('push', '--force', 'origin', 'HEAD:refs/heads/task/B'); s.git('checkout', 'task/B')
        self.assertEqual(s.head(), local)
        self.assertEqual(s.git('cat-file', '-e', rewrite + '^{commit}').returncode, 0)
        self.assertEqual(s.git('merge-base', '--is-ancestor', rewrite, local, check=False).returncode, 1)
        self.assertEqual(s.register('DIVERGED', local, 'B2')['status'], 'blocked')
        self.assertNotIn('DIVERGED', s.store.load()['tasks'])

    def test_published_synced_round_requires_verification_then_delivers(self):
        s = self.scenario(); s.synced()
        self.assertEqual(s.work('B2')['state'], 'started')
        self.assertEqual(len(s.trace['prompts']), 1)
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'blocked')
        s.verification('B2')
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'pass')
        self.assertEqual(s.routing()['status'], 'pass')
        (s.repo / '.koe-evidence/B2.json').write_text('{}')
        self.assertEqual(s.root_check('B2', 'pr')['status'], 'blocked')

    def test_ci_merge_checkout_cannot_replace_the_published_source(self):
        s = self.scenario(); s.b1(); s.advance_default()
        s.git('checkout', '--detach', s.m1)
        conflict = s.git('merge', '--no-ff', 'task/B', '-m', 'synthetic PR merge', check=False)
        self.assertEqual(conflict.returncode, 1)
        (s.repo / 'file.txt').write_text('synthetic merge result\n'); merged = s.commit('synthetic PR merge resolved')
        self.assertEqual(s.git('merge-base', '--is-ancestor', s.m1, merged, check=False).returncode, 0)
        result = s.routing()
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual(result['source_head'], s.b1_sha)
        self.assertEqual(result['checked_commit'], merged)
        self.assertNotEqual(result['source_head'], merged)
        self.assertIn(s.b1_sha, result['checked_parents'])
        self.assertIn(s.m1, result['checked_parents'])

    def test_runtime_still_rejects_default_merge_authorization(self):
        s = self.scenario()
        with self.assertRaisesRegex(StateError, 'invalid authorization'):
            RunStore(s.root / 'forbidden').initialize('forbidden', s.store.load()['scope'], dict(merge_default=True))
        self.assertFalse(s.store.load()['authorization']['merge_default'])


if __name__ == '__main__': unittest.main()
