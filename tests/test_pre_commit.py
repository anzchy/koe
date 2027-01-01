"""The optional pre-commit check looks at what is committed and never passes in silence."""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
HOOK = 'tools/git-hooks/pre-commit'
TOOLS = ('credential_guard.py', 'design_tokens.py', 'swift_test_waits.py')
SLEEPING = 'func later() {\n    Thread.sleep(forTimeInterval: 1)\n}\n'


class PreCommitTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        # A space in the path, as in many home folders.
        self.root = Path(folder.name).resolve() / 'a checkout'
        self.scratch = Path(folder.name).resolve() / 'scratch'
        self.scratch.mkdir()
        self.environment = {name: value for name, value in os.environ.items() if not name.startswith('GIT_')}
        self.environment.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1', TMPDIR=str(self.scratch))
        for name in (HOOK, *('tools/ci/' + tool for tool in TOOLS), 'contracts/design-tokens.json',
                     'apps/apple/KoeApp/Sources/KoeAppUI/Design/KoeTokens.swift',
                     'apps/apple/KoeApp/App/Assets.xcassets/AccentColor.colorset/Contents.json'):
            (self.root / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / name, self.root / name)
        self.write('tools/ci/swift_test_waits_baseline.json', '{"version": 1, "counts": {}}')
        self.write('apps/apple/KoeApp/Tests/ATests.swift', 'struct A {}\n')
        self.git('init', '-q')
        self.git('config', 'core.hooksPath', 'tools/git-hooks')

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')

    def git(self, *arguments, check=True, **environment):
        return subprocess.run(['git', '-c', 'user.name=synthetic', '-c', 'user.email=synthetic@example.invalid',
                               '-c', 'commit.gpgsign=false', *arguments], cwd=self.root,
                              env={**self.environment, **environment}, check=check, capture_output=True, text=True)

    def commit(self, *arguments, **environment):
        result = self.git('commit', '-q', '-m', 'synthetic', *arguments, check=False, **environment)
        self.assertEqual(list(self.scratch.iterdir()), [], 'the temporary copy must be removed')
        return result.returncode, result.stdout + result.stderr

    def test_a_clean_commit_passes_and_says_what_it_did_not_run(self):
        self.git('add', '-A')
        code, text = self.commit()
        self.assertEqual(code, 0, text)
        for name in ('credentials', 'design values', 'Swift test waits'):
            self.assertIn('ok       ' + name, text)
        self.assertIn('not run  Swift credentials', text)

    def test_each_problem_stops_the_commit(self):
        self.git('add', '-A')
        self.assertEqual(self.commit()[0], 0)
        for name, text, label in (('apps/apple/KoeApp/Tests/BTests.swift', SLEEPING, 'Swift test waits'),
                                  ('apps/apple/KoeApp/Sources/KoeAppUI/V.swift', 'let gap: CGFloat = 12\n', 'design values'),
                                  ('tool.py', "password = 'synthetic-" + "value'\n", 'credentials')):
            with self.subTest(label=label):
                self.write(name, text)
                self.git('add', name)
                code, output = self.commit()
                self.assertEqual(code, 1, output)
                self.assertIn('FAILED   ' + label, output)
                self.git('rm', '-q', '-f', name)

    def test_only_the_staged_content_counts(self):
        self.git('add', '-A')
        self.assertEqual(self.commit()[0], 0)
        name = 'apps/apple/KoeApp/Tests/ATests.swift'
        self.write(name, 'struct B {}\n')
        self.git('add', name)
        self.write(name, SLEEPING)  # not staged, and not part of the commit
        self.assertEqual(self.commit()[0], 0)
        self.git('add', name)
        self.write(name, 'struct B {}\n')  # repaired only in the folder
        self.assertEqual(self.commit()[0], 1)
        self.write(name, SLEEPING)
        self.git('reset', '-q')
        self.assertEqual(self.commit('-a')[0], 1)  # Git uses a temporary index here
        self.assertEqual(self.commit('--', name)[0], 1)

    def test_a_missing_tool_is_named_and_the_others_still_run(self):
        (self.root / 'tools/ci/design_tokens.py').unlink()
        self.git('add', '-A')
        code, text = self.commit()
        self.assertEqual(code, 0, text)
        self.assertIn('SKIPPED  design values', text)
        self.assertIn('ok       Swift test waits', text)

    def test_without_python_everything_is_named_as_skipped(self):
        self.git('add', '-A')
        tools = self.scratch.parent / 'bin'
        tools.mkdir()
        for name in ('git', 'bash', 'mktemp', 'rm', 'sh'):
            (tools / name).symlink_to(shutil.which(name))
        result = subprocess.run([str(tools / 'bash'), HOOK], cwd=self.root, capture_output=True, text=True,
                                env={**self.environment, 'PATH': str(tools)})
        text = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, text)
        self.assertIn('python3 was not found', text)
        for name in ('credentials', 'design values', 'Swift test waits'):
            self.assertIn('SKIPPED  ' + name, text)

    def test_the_hook_changes_no_settings_and_runs_in_the_system_shell(self):
        before = (self.root / '.git/config').read_bytes()
        self.git('add', '-A')
        self.commit()
        self.assertEqual((self.root / '.git/config').read_bytes(), before)
        commands = [line for line in (ROOT / HOOK).read_text().splitlines() if not line.startswith('#')]
        self.assertFalse(any('git config' in line for line in commands))
        self.assertTrue((ROOT / HOOK).stat().st_mode & stat.S_IXUSR)
        self.assertEqual(subprocess.run(['/bin/bash', '-n', str(ROOT / HOOK)], capture_output=True).returncode, 0)

    def test_it_runs_the_checks_that_ci_runs(self):
        commands = json.dumps(json.loads((ROOT / '.github/workflows/koe-p1.yml').read_text()))
        source = (ROOT / HOOK).read_text()
        for tool in TOOLS:
            self.assertIn(tool, source)
        self.assertIn('credential_guard.py', commands)
        self.assertIn('swift_test_waits.py', commands)


if __name__ == '__main__':
    unittest.main()
