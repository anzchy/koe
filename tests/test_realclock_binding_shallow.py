"""Real local Git interoperability controls; Root executes, no network/native.

The baseline-compatible class imports only the pre-existing cli_binding/Invalid
API. On a2: full is expected to pass and depth1 to fail by an assertion, not an
import/setup error. All other cases are candidate guard tests, not baseline RED.
"""
import contextlib
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import realclock_observation as observation


class LocalGitCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='realclock-local-git-')
        self.addCleanup(temporary.cleanup)
        self.sandbox = Path(temporary.name).resolve()
        self.full = self.sandbox / 'full'
        self.shallow = self.sandbox / 'shallow'
        self.hooks = self.sandbox / 'no-hooks'; self.hooks.mkdir()
        # No system/global Git config, credentials, user identity or protocols.
        # These process-only settings never edit global/shared configuration.
        self.git_env = dict(PATH=os.defpath, GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
                            GIT_TERMINAL_PROMPT='0', GIT_ALLOW_PROTOCOL='file',
                            GIT_AUTHOR_NAME='Synthetic', GIT_AUTHOR_EMAIL='synthetic@example.invalid',
                            GIT_COMMITTER_NAME='Synthetic', GIT_COMMITTER_EMAIL='synthetic@example.invalid')
        self.children = []
        self.addCleanup(self.assert_children_reaped)
        self.git('init', '--initial-branch=main', str(self.full))
        self.git('commit', '--allow-empty', '-m', 'synthetic-base', repo=self.full)
        self.base = self.git('rev-parse', 'HEAD', repo=self.full)
        self.tree = self.git('rev-parse', 'HEAD^{tree}', repo=self.full)
        self.git('checkout', '-b', 'feature', repo=self.full)
        self.git('commit', '--allow-empty', '-m', 'synthetic-feature', repo=self.full)
        self.source = self.git('rev-parse', 'HEAD', repo=self.full)
        self.git('checkout', 'main', repo=self.full)
        self.git('commit', '--allow-empty', '-m', 'synthetic-main', repo=self.full)
        self.side = self.git('rev-parse', 'HEAD', repo=self.full)
        self.git('merge', '--no-ff', 'feature', '-m', 'synthetic-merge', repo=self.full)
        self.head = self.git('rev-parse', 'HEAD', repo=self.full)
        self.git('clone', '--no-local', '--depth', '1', '--branch', 'main', self.full.as_uri(), str(self.shallow))
        self.assertEqual(self.git('rev-parse', 'HEAD', repo=self.shallow), self.head)
        self.assertEqual(self.git('rev-parse', '--is-shallow-repository', repo=self.shallow), 'true')

    def git(self, *args, repo=None, raw=None):
        argv = ['git', '--no-optional-locks', '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=' + str(self.hooks),
                '-c', 'protocol.file.allow=always']
        if repo is not None: argv += ['-C', str(repo)]
        process = subprocess.Popen([*argv, *args], stdin=subprocess.PIPE if raw is not None else subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=self.git_env,
                                   start_new_session=True)
        self.children.append(process)
        try:
            data, _ = process.communicate(raw, timeout=15)
        except subprocess.TimeoutExpired:
            if process.poll() is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)  # this newly owned fixture session only
            process.communicate(timeout=3)
            self.fail('synthetic Git setup deadline; not behavior RED')
        self.assertEqual(process.returncode, 0, 'synthetic Git setup failed; not behavior RED')
        self.assertLessEqual(len(data), 8192, 'synthetic command output limit')
        return data.decode('ascii').strip()

    def assert_children_reaped(self):
        for process in self.children:
            self.assertIsNotNone(process.poll(), 'owned synthetic Git child remains')
            process.wait(timeout=3)

    def binding(self, repo, head=None, event='pull_request', github_sha=None):
        head = self.head if head is None else head
        env = dict(self.git_env, GITHUB_EVENT_NAME=event, GITHUB_SHA=head if github_sha is None else github_sha)
        with mock.patch.dict(os.environ, env, clear=True):
            try:
                return observation.cli_binding(repo, head)
            except observation.Invalid:
                return None

    def literal(self, raw):
        return self.git('hash-object', '--literally', '-t', 'commit', '-w', '--stdin', repo=self.full, raw=raw)

    def header(self, parents, *, folded=b'', message=b'synthetic-message\n'):
        return (('tree ' + self.tree + '\n' + ''.join('parent ' + parent + '\n' for parent in parents) +
                 'author Synthetic <synthetic@example.invalid> 1 +0000\n' +
                 'committer Synthetic <synthetic@example.invalid> 1 +0000\n').encode() + folded + b'\n' + message)

    def parents(self, oid):
        with mock.patch.dict(os.environ, self.git_env, clear=True):
            return observation._commit_parents(self.full, oid)


class ShallowBindingCompatibilityTests(LocalGitCase):
    def test_full_repository_keeps_the_existing_source_binding(self):
        self.assertEqual(self.git('show', '-s', '--format=%P', self.head, repo=self.full).split(), [self.side, self.source])
        self.assertEqual(self.binding(self.full), self.source)

    def test_same_depth1_object_binds_the_same_raw_second_parent(self):
        self.assertEqual(self.git('show', '-s', '--format=%P', self.head, repo=self.shallow), '')
        self.assertEqual(self.git('rev-parse', 'HEAD^{tree}', repo=self.full),
                         self.git('rev-parse', 'HEAD^{tree}', repo=self.shallow))
        # An existing API rejection is deliberately turned into an ordinary
        # behavior assertion, so baseline RED cannot be an exception/setup error.
        self.assertEqual(self.binding(self.shallow), self.source)


class ShallowBindingPolicyTests(LocalGitCase):
    def test_wrong_github_sha_and_wrong_checked_head_are_rejected(self):
        for repo in (self.full, self.shallow):
            self.assertIsNone(self.binding(repo, github_sha=self.base))
            self.assertIsNone(self.binding(repo, head=self.source, github_sha=self.source))

    def test_unsupported_or_missing_event_has_no_source_fallback(self):
        for event in ('pull_request_target', 'schedule', ''):
            with self.subTest(event=event):
                self.assertIsNone(self.binding(self.shallow, event=event))
        env = dict(self.git_env, GITHUB_SHA=self.head, SOURCE_HEAD=self.source)
        with mock.patch.dict(os.environ, env, clear=True), self.assertRaises(observation.Invalid):
            observation.cli_binding(self.shallow, self.head)

    def test_root_and_single_parent_commits_are_not_pr_merge_bindings(self):
        for oid in (self.base, self.source):
            with self.subTest(parent_count=0 if oid == self.base else 1):
                self.git('checkout', '--detach', oid, repo=self.full)
                self.assertEqual(self.git('rev-parse', 'HEAD', repo=self.full), oid)
                self.assertIsNone(self.binding(self.full, head=oid, github_sha=oid))

    def test_push_and_manual_keep_checked_head_even_when_shallow(self):
        for event in ('push', 'workflow_dispatch'):
            for repo in (self.full, self.shallow):
                self.assertEqual(self.binding(repo, event=event), self.head)


class ShallowRawCommitTests(LocalGitCase):
    def test_octopus_parent_count_rejected_through_actual_binding(self):
        oid = self.git('commit-tree', self.tree, '-p', self.side, '-p', self.source, '-p', self.base,
                       '-m', 'synthetic-octopus', repo=self.full)
        self.git('checkout', '--detach', oid, repo=self.full)
        self.assertIsNone(self.binding(self.full, head=oid, github_sha=oid))

    def test_duplicate_invalid_and_noncanonical_parent_headers_are_rejected(self):
        variants = [self.header([self.side, self.side]), self.header([self.side, 'G' * 40]),
                    self.header([self.side, self.source]).replace(('parent ' + self.source).encode(), ('parent ' + self.source + ' extra').encode()),
                    self.header([self.side, self.source]).replace(b'author Synthetic', ('parent ' + self.base + '\nauthor Synthetic').encode())]
        for raw in variants:
            oid = self.literal(raw)
            with self.assertRaises(observation.Invalid): self.parents(oid)

    def test_message_and_folded_parent_text_are_not_top_level_headers(self):
        raw = self.header([self.side, self.source], folded=('gpgsig SYNTHETIC-OPAQUE\n parent ' + self.base + '\n').encode(),
                          message=('parent ' + self.base + '\n' + 'x' * 100000 + '\n').encode())
        self.assertEqual(self.parents(self.literal(raw)), [self.side, self.source])

    def test_message_or_continuation_cannot_supply_the_missing_parent(self):
        for raw in [self.header([self.side], message=('parent ' + self.source + '\n').encode()),
                    self.header([self.side], folded=('gpgsig SYNTHETIC-OPAQUE\n parent ' + self.source + '\n').encode())]:
            with self.assertRaises(observation.Invalid): self.parents(self.literal(raw))

    def test_malformed_and_oversized_real_object_headers_are_rejected(self):
        variants = [self.header([self.side, self.source]).replace(b'tree ', b'bad-tree ', 1),
                    self.header([self.side, self.source]).replace(b'\n\n', b'\n', 1),
                    self.header([self.side, self.source], folded=b'gpgsig ' + b'x' * 70000 + b'\n')]
        for raw in variants:
            with self.assertRaises(observation.Invalid): self.parents(self.literal(raw))

    def test_noncommit_object_is_not_peeled_or_treated_as_a_commit(self):
        oid = self.git('hash-object', '-w', '--stdin', repo=self.full, raw=self.header([self.side, self.source]))
        with self.assertRaises(observation.Invalid): self.parents(oid)

    def test_replace_ref_cannot_change_the_original_merge_source(self):
        replacement = self.git('commit-tree', self.tree, '-p', self.source, '-p', self.base,
                               '-m', 'synthetic-replacement', repo=self.full)
        self.git('replace', self.head, replacement, repo=self.full)
        self.assertEqual(self.git('show', '-s', '--format=%P', self.head, repo=self.full).split(), [self.source, self.base])
        self.assertEqual(self.binding(self.full), self.source)
        self.assertEqual(self.parents(self.head), [self.side, self.source])


class ShallowReaderResourceTests(unittest.TestCase):
    def child_reader(self, code, *, timeout=None):
        real_popen = subprocess.Popen
        owned = []
        def launch(argv, **kwargs):
            self.assertIn('--no-replace-objects', argv)
            self.assertEqual(argv[-2:], ['cat-file', '--batch'])
            child = real_popen([sys.executable, '-c', code], **kwargs)
            owned.append(child)
            return child
        with mock.patch.object(observation.subprocess, 'Popen', side_effect=launch), \
                mock.patch.object(observation, '_COMMIT_TIMEOUT', 0.1 if timeout is None else timeout):
            with self.assertRaises(observation.Invalid):
                observation._commit_parents(ROOT, 'f' * 40)
        self.assertEqual(len(owned), 1)
        self.assertIsNotNone(owned[0].poll())
        owned[0].wait(timeout=2)
        self.assertTrue(owned[0].stdin.closed and owned[0].stdout.closed)

    def test_silent_owned_reader_times_out_and_is_reaped(self):
        # A process-guard fault fixture, not a clock/queue test or real Git proof.
        self.child_reader('import signal;signal.pause()')

    def test_oversized_owned_reader_is_stopped_without_forwarding_raw_output(self):
        data = b'f' * 40 + b' commit 1000000\n' + b'x' * 70000
        self.child_reader('import sys,signal;sys.stdout.buffer.write(' + repr(data) + ');sys.stdout.flush();signal.pause()', timeout=3)


if __name__ == '__main__':
    unittest.main()
