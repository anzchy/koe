"""Real isolated Git objects + mock GitHub. No actual project refs/index/network writes."""
import contextlib
import copy
import io
import hashlib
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
sys.path.insert(0, str(ROOT / 'tools/ci'))
import delivery_policy as dp

ACCEPTED = json.loads((ROOT / dp.POLICY_PATH).read_text())
GIT_ENV = dict(os.environ, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
               GIT_TERMINAL_PROMPT='0')


class ObjectFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name).resolve()
        self.git('init', '-b', 'main')
        for path, data in ((dp.POLICY_PATH, json.dumps(ACCEPTED)),
                           (dp.RUNNER_PATH, (ROOT / dp.RUNNER_PATH).read_text()), ('file.txt', 'base')):
            file = self.repo / path; file.parent.mkdir(parents=True, exist_ok=True); file.write_text(data)
        self.git('add', '.'); self.git('commit', '-m', 'accepted base'); self.a = self.git('rev-parse', 'HEAD')
        self.git('checkout', '-b', 'task/50')
        (self.repo / 'task.txt').write_text('source')
        self.git('add', '.'); self.git('commit', '-m', 'source'); self.b = self.git('rev-parse', 'HEAD')
        self.git('checkout', 'main')
        (self.repo / 'main.txt').write_text('default update')
        self.git('add', '.'); self.git('commit', '-m', 'default'); self.c = self.git('rev-parse', 'HEAD')
        self.git('checkout', '--detach', self.c); self.git('merge', '--no-ff', 'task/50', '-m', 'merge checkout')
        self.merge = self.git('rev-parse', 'HEAD')
        self.default = self.a; self.legacy_base = self.a; self.pr_head = self.b; self.target = 'main'; self.number = 50
        self.requested_repo = dp.REPOSITORY; self.repo_id = dp.REPOSITORY_ID
        self.calls = []

    def git(self, *args):
        result = subprocess.run(['git', '-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
            '-C', str(self.repo), *args], capture_output=True, text=True, env=GIT_ENV)
        if result.returncode: self.fail('fixture Git command failed: ' + repr(args) + '\n' + result.stderr)
        return result.stdout.strip()

    def external(self, argv, **kwargs):
        self.calls.append(argv)
        if argv[0] == 'gh':
            self.assertEqual(argv[1:4], ['api', '--method', 'GET'])
            path = argv[-1]
            if path in {'repos/' + alias for alias in dp.ALIASES}:
                value = dict(id=self.repo_id, node_id=dp.NODE_ID, full_name=dp.REPOSITORY, default_branch='main')
            elif '/git/ref/heads/' in path:
                name = unquote(path.split('/git/ref/heads/')[1])
                value = dict(ref='refs/heads/' + name, object=dict(type='commit', sha=self.default if name == 'main' else self.legacy_base))
            elif '/pulls?' in path:
                value = [[]]  # complete paginated mock; no merged reuse
            elif '/pulls/' in path:
                value = dict(number=self.number, state='open', merged_at=None,
                    head=dict(ref='task/50', sha=self.pr_head, repo=dict(id=dp.REPOSITORY_ID)),
                    base=dict(ref=self.target, repo=dict(id=dp.REPOSITORY_ID)))
            else: self.fail('unexpected GitHub GET: ' + path)
            return subprocess.CompletedProcess(argv, 0, json.dumps(value), '')
        if argv[0] == 'herdr':
            agent = dict(pane_id='w2:p2', terminal_id='term_fixture', foreground_cwd=str(self.repo), agent_status='idle')
            return subprocess.CompletedProcess(argv, 0, json.dumps(dict(result=dict(agent=agent))), '')
        self.assertEqual(argv[0], 'git')
        self.assertIn(argv[3], {'cat-file', 'rev-parse', 'show', 'merge-base', 'ls-tree', 'branch', 'status'})
        return subprocess.run(argv, capture_output=True, text=True,
                              env=dict(GIT_ENV, GIT_OPTIONAL_LOCKS='0'))

    def adapter(self, **kwargs):
        return dp.GitHubQuery(self.repo, self.requested_repo, pr=self.number, accepted=ACCEPTED,
                             run=self.external, **kwargs)

    def event(self):
        return dict(number=self.number, pull_request=dict(number=self.number,
            head=dict(sha=self.pr_head), base=dict(ref=self.target)))

    def test_merge_checkout_is_observation_not_source_head(self):
        result = dp.collect(dp.REPOSITORY, query=self.adapter())
        self.assertEqual(result['status'], 'pass')
        f = result['facts']
        self.assertEqual(f['source_head'], self.b)
        self.assertEqual(f['checked_commit'], self.merge)
        self.assertEqual(f['checked_parents'], [self.c, self.b])
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'pass')
        self.assertNotEqual(f['source_head'], f['checked_commit'])
        # The merge commit includes C, but the actual PR source B does not.
        self.default = self.c
        f = dp.collect(dp.REPOSITORY, query=self.adapter())['facts']
        self.assertFalse(f['default_is_ancestor'])
        self.assertEqual(dp.evaluate(None, f, ACCEPTED, phase='routing')['status'], 'blocked')
        self.assertFalse(any('fetch' in call for call in self.calls))

    def test_new_mode_preflight_collects_real_extra_reads_without_writes(self):
        sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
        import preflight
        self.git('checkout', 'task/50')
        f = dp.collect(dp.REPOSITORY, query=self.adapter())['facts']
        record = dp.route_registration(f, ACCEPTED)
        before = (self.repo / '.git/index').read_bytes()
        refs = self.git('show-ref')
        plan = dict(task_id='T1', pane='w2:p2', terminal='term_fixture', cwd=str(self.repo),
            branch='task/50', head=self.b, write_set=['docs/a.md'], delivery=record, pr=50)
        snapshot = preflight.collect(plan, run=self.external, which=lambda name: None)
        self.assertIn('delivery_facts', snapshot, 'protected collector patch has not been applied')
        self.assertEqual(snapshot['delivery_facts']['source_head'], self.b)
        self.assertEqual(preflight.validate_snapshot(plan, snapshot)['status'], 'ready')
        self.assertEqual((self.repo / '.git/index').read_bytes(), before)
        self.assertEqual(self.git('show-ref'), refs)
        self.assertTrue(any(argv[0] == 'gh' for argv in self.calls))
        self.assertFalse(any('fetch' in argv for argv in self.calls))

    def test_planning_entry_generates_snapshot_from_live_default_without_pr(self):
        sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
        import preflight
        from runtime import RunStore
        entry = getattr(preflight, 'register_plan', None)
        self.assertTrue(callable(entry), 'protected planning entry patch has not been applied')
        self.git('branch', 'task/start', self.a)
        store = RunStore(self.repo / 'planning-state')
        store.initialize('plan50', dict(repo='anzchy/getseed-app', spec=50, issues=[50],
            integration_branch='spec/50', default_branch='main', delivery_policy=dict(schema=1, version=1)),
            dict(merge_default=False))
        payload = dict(task_id='START', metadata=dict(issue=50, head=self.a, base=self.a, attempt='r1',
            source=dict(cwd=str(self.repo), branch='task/start')))
        result = entry(payload, store, run=self.external)
        self.assertEqual(result['status'], 'pass')
        r = store.load()['tasks']['START']['delivery']
        self.assertEqual(r['default']['name'], 'main'); self.assertEqual(r['starting_point'], self.a)
        self.assertEqual(r['fixed_head'], self.a); self.assertEqual(r['repository'], dp.REPOSITORY)
        self.assertEqual(result['accepted_commit'], self.a)
        self.assertNotIn('pr', store.load()['tasks']['START'])

    def test_legacy_anchor_uses_accepted_record_and_real_objects_not_caller_flags(self):
        accepted = copy.deepcopy(ACCEPTED)
        accepted['legacy'][0].update(head_ref='task/50', anchor=self.a)
        self.number = 45; self.target = 'spec/35-local-library'; self.default = self.c
        adapter = dp.GitHubQuery(self.repo, pr=45, accepted=accepted, run=self.external)
        result = dp.collect(dp.REPOSITORY, query=adapter)
        self.assertEqual(result['status'], 'pass'); f = result['facts']
        self.assertFalse(f['default_is_ancestor']); self.assertTrue(f['base_is_ancestor'])
        self.assertEqual(f['continuity']['anchor'], self.a)
        self.assertEqual(dp.evaluate(None, f, accepted, phase='routing')['status'], 'pass')
        r = dp.route_registration(f, accepted); r['anchor'] = self.c
        self.assertEqual(dp.evaluate(r, f, accepted)['status'], 'blocked')
        accepted['legacy'][0]['anchor'] = self.c
        adapter = dp.GitHubQuery(self.repo, pr=45, accepted=accepted,
            registration=dict(r, authorized_sync=True), run=self.external)
        f = dp.collect(dp.REPOSITORY, query=adapter)['facts']
        self.assertFalse(f['continuity']['authorized_sync'])
        self.assertEqual(dp.evaluate(None, f, accepted, phase='routing')['status'], 'blocked')

    def test_missing_source_or_default_objects_block_without_fetch(self):
        for missing in ('source', 'default'):
            with self.subTest(missing=missing):
                self.pr_head = 'd' * 40 if missing == 'source' else self.b
                self.default = 'e' * 40 if missing == 'default' else self.a
                result = dp.collect(dp.REPOSITORY, query=self.adapter())
                self.assertEqual(result['status'], 'blocked')
        self.assertFalse(any('fetch' in call for call in self.calls))

    def test_verified_old_alias_only_and_wrong_repository_blocked(self):
        self.requested_repo = 'anzchy/getseed-app'
        self.assertEqual(dp.collect(self.requested_repo, query=self.adapter())['status'], 'pass')
        self.repo_id = 123
        self.assertEqual(dp.collect(self.requested_repo, query=self.adapter())['status'], 'blocked')
        self.requested_repo = 'other/repo'; count = len(self.calls)
        self.assertEqual(dp.collect(self.requested_repo, query=self.adapter())['status'], 'blocked')
        self.assertEqual(len(self.calls), count)

    def test_accepted_git_blob_ignores_candidate_json_exception(self):
        candidate = copy.deepcopy(ACCEPTED); extra = copy.deepcopy(candidate['legacy'][0])
        extra.update(pr=51, registration_id='unrelated', head_ref='task/50')
        candidate['legacy'].append(extra)
        (self.repo / dp.POLICY_PATH).write_text(json.dumps(candidate))
        result = dp.accepted_from_git(self.repo, self.a, run=self.external, check_runner=True)
        self.assertEqual(result['status'], 'pass'); self.assertEqual(result['policy'], ACCEPTED)
        self.number = 51; self.target = 'spec/35-local-library'
        f = dp.collect(dp.REPOSITORY, query=self.adapter())['facts']
        self.assertEqual(dp.evaluate(None, f, result['policy'], phase='routing', candidate_policy=candidate)['status'], 'blocked')

    def test_formal_ci_receipt_has_source_and_default_not_private_evidence(self):
        result = dp.ci_check(self.repo, self.event(), run=self.external)
        self.assertEqual(result['status'], 'pass'); self.assertTrue(result['formal'])
        self.assertEqual(result['assurance'], 'routing')
        self.assertEqual(result['source_head'], self.b); self.assertEqual(result['accepted_commit'], self.a)
        self.assertEqual(result['checked_commit'], self.merge)
        self.assertNotIn('evidence_head', result)
        event = self.event(); event['pull_request']['head']['sha'] = 'f' * 40
        self.assertEqual(dp.ci_check(self.repo, event, run=self.external)['status'], 'blocked')

    def test_bootstrap_and_incomplete_deployment_do_not_forge_pass(self):
        self.git('checkout', '--detach', self.a)
        self.git('rm', dp.POLICY_PATH, dp.RUNNER_PATH); self.git('commit', '-m', 'pre policy')
        before = self.git('rev-parse', 'HEAD')
        result = dp.accepted_from_git(self.repo, before, run=self.external)
        self.assertEqual(result['status'], 'bootstrap_required'); self.assertFalse(result['formal'])
        self.assertNotEqual(result['assurance'], 'routing')
        file = self.repo / dp.POLICY_PATH; file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(json.dumps(ACCEPTED)); self.git('add', dp.POLICY_PATH); self.git('commit', '-m', 'incomplete')
        incomplete = self.git('rev-parse', 'HEAD')
        self.assertEqual(dp.accepted_from_git(self.repo, incomplete, run=self.external)['status'], 'blocked')
        self.assertEqual(dp.accepted_from_git(self.repo, 'f' * 40, run=self.external)['status'], 'blocked')

    def test_root_final_reads_real_store_report_and_cannot_substitute_ci_binding(self):
        sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
        from runtime import RunStore
        store = RunStore(self.repo / 'root-state')
        store.initialize('root50', dict(repo=dp.REPOSITORY, spec=50, issues=[50],
            integration_branch='spec/50', default_branch='main', delivery_policy=dict(schema=1, version=1)),
            dict(merge_default=False))
        f = dp.collect(dp.REPOSITORY, query=self.adapter())['facts']
        r = dp.route_registration(f, ACCEPTED); r.update(registration_id='root50/T1', fixed_head=self.b)
        folder = self.repo / '.koe-evidence'; folder.mkdir()
        file = folder / 'verification.json'
        file.write_text(json.dumps(dict(verification=dict(pr=50, base=self.a, head=self.b, attempt='r1',
                                                         verdict='PASS', unresolved=[]))))
        task = dict(issue=50, attempt='r1', head=self.b, base=self.a, pr=50, delivery=r,
            source=dict(cwd=str(self.repo), branch='task/50'),
            reports=[dict(path='.koe-evidence/verification.json', sha256=hashlib.sha256(file.read_bytes()).hexdigest())])
        store.register_task('T1', task)
        result = dp.check_root(store, 'T1', cwd=self.repo, run=self.external)
        self.assertEqual(result['status'], 'pass'); self.assertEqual(result['assurance'], 'root_policy')
        file.write_text('{}')
        result = dp.check_root(store, 'T1', cwd=self.repo, run=self.external)
        self.assertEqual(result['status'], 'blocked')
        self.assertEqual(dp.ci_check(self.repo, self.event(), run=self.external)['status'], 'pass')

    def test_no_pr_event_is_non_gate(self):
        result = dp.ci_check(self.repo, {}, run=self.external)
        self.assertEqual(result['status'], 'not_applicable'); self.assertFalse(result['formal'])
        self.assertEqual(self.calls, [])

    def test_collector_failure_output_redacted(self):
        def bad(argv, **kw):
            return subprocess.CompletedProcess(argv, 1, 'https://user:SECRET@invalid raw stdout', 'private failure')
        result = dp.collect(dp.REPOSITORY, query=dp.GitHubQuery(self.repo, pr=50, run=bad))
        self.assertEqual(result['status'], 'blocked')
        self.assertNotIn('SECRET', json.dumps(result)); self.assertNotIn('https://', json.dumps(result))

    def test_cli_blocked_exit_nonzero_bootstrap_not_formal_pass(self):
        for state, expected in [('blocked', 1), ('bootstrap_required', 0)]:
            result = dp.receipt(state, assurance='none', formal=False)
            with patch.object(dp, 'ci_check', return_value=result), contextlib.redirect_stdout(io.StringIO()) as out:
                event = self.repo / 'event.json'; event.write_text(json.dumps(self.event()))
                code = dp.main(['--cwd', str(self.repo), '--event', str(event)])
            self.assertEqual(code, expected)
            self.assertEqual(json.loads(out.getvalue())['status'], state)


if __name__ == '__main__': unittest.main()
