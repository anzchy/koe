"""Deterministic timing/cost controls; no performance or native claim."""
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools/ci'))
import ci_timing as timing


class TimingTests(unittest.TestCase):
    def test_actual_invocation_result_and_failure_exit_are_preserved_without_raw_metadata(self):
        rows = []; calls = []
        completed = subprocess.CompletedProcess(['private-command'], 7, 'private-payload', 'private-error')
        def run(argv, **kwargs):
            calls.append((argv, kwargs)); return completed
        ticks = iter((10.0, 12.5))
        out = timing.timed_run(['private-command'], stage='test', lane='macos', run=run,
                              clock=lambda: next(ticks), emit=rows.append,
                              context={'head': 'a' * 40, 'xcode': '26.2', 'os': '/private/path',
                                       'argv': ['private-command'], 'token': 'private-payload'})
        self.assertIs(out, completed)
        self.assertEqual(len(calls), 1)
        self.assertEqual((rows[0]['exit_code'], rows[0]['duration_seconds']), (7, 2.5))
        self.assertEqual(set(rows[0]), {'schema', 'stage', 'lane', 'duration_seconds', 'exit_code', 'head', 'xcode'})
        self.assertNotIn('private', json.dumps(rows))

    def test_exception_emits_fixed_failure_and_invalid_clock_rejects(self):
        rows = []
        def fail(argv): raise OSError('private failure')
        with self.assertRaises(OSError):
            timing.timed_run([], stage='build', lane='macos', run=fail, emit=rows.append)
        self.assertEqual(rows[0]['exit_code'], 125)
        ticks = iter((2, 1))
        with self.assertRaises(ValueError):
            timing.timed_run([], stage='test', lane='fixture', clock=lambda: next(ticks),
                             run=lambda argv: subprocess.CompletedProcess(argv, 0))

    def test_command_stage_distinguishes_real_resolve_build_test(self):
        for argv, expected in ((['swift', 'package', 'resolve'], 'resolve'),
                               (['xcodebuild', '-resolvePackageDependencies'], 'resolve'),
                               (['swift', 'build'], 'build'), (['swift', 'test'], 'test'),
                               (['python', '-m', 'unittest'], 'test'), (['swift', '--version'], 'check')):
            self.assertEqual(timing.command_stage(argv), expected)

    def test_input_fingerprint_rejects_symlinked_source_parents(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); outside = root / 'outside'; outside.mkdir()
            (outside / 'Package.swift').write_text('synthetic')
            apple = root / 'apps/apple'; apple.mkdir(parents=True)
            (apple / 'KoeKit').symlink_to(outside, target_is_directory=True)
            with self.assertRaises(ValueError): timing.input_digest(root)

    def test_cli_failure_returns_command_exit_and_keeps_raw_output_private(self):
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / 'command.log'; out = io.StringIO()
            result = subprocess.CompletedProcess([], 7, 'private-command-output', 'private-error')
            with patch.object(timing.subprocess, 'run', return_value=result), redirect_stdout(out):
                code = timing.main(['run', '--stage', 'test', '--lane', 'macos', '--log', str(log),
                                    '--head', 'a' * 40, '--os', '26.2', '--xcode', '26.2',
                                    '--swift', '6.2', '--sdk', '26.2', '--', 'synthetic-tool'])
            self.assertEqual(code, 7)
            self.assertIn('private-command-output', log.read_text())
            self.assertNotIn('private-', out.getvalue())
            self.assertEqual(json.loads(out.getvalue().removeprefix('koe-ci-timing '))['exit_code'], 7)

    def test_invalid_candidate_identity_never_runs_a_command(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(timing.subprocess, 'run') as run, redirect_stdout(io.StringIO()):
            code = timing.main(['run', '--stage', 'build', '--lane', 'macos', '--log', str(Path(temp) / 'log'),
                                '--head', 'stale-or-private', '--os', '26.2', '--xcode', '26.2',
                                '--swift', '6.2', '--sdk', '26.2', '--', 'synthetic-tool'])
            self.assertEqual(code, 125)
            run.assert_not_called()

    def test_stdout_machine_value_stays_separate_from_stderr_warnings(self):
        with tempfile.TemporaryDirectory() as temp:
            log = Path(temp) / 'raw'; stdout = Path(temp) / 'path'
            result = subprocess.CompletedProcess([], 0, '/synthetic/bin\n', 'synthetic warning\n')
            with patch.object(timing.subprocess, 'run', return_value=result), redirect_stdout(io.StringIO()):
                code = timing.main(['run', '--stage', 'check', '--lane', 'macos', '--log', str(log),
                                    '--stdout-log', str(stdout), '--head', 'a' * 40, '--os', '26.2',
                                    '--xcode', '26.2', '--swift', '6.2', '--sdk', '26.2', '--', 'synthetic'])
            self.assertEqual(code, 0)
            self.assertEqual(stdout.read_text(), '/synthetic/bin\n')
            self.assertIn('synthetic warning', log.read_text())

    def test_overlapping_jobs_have_separate_queue_execution_wall_and_runner_cost(self):
        jobs = [dict(created_at='2026-01-01T00:00:10Z', started_at='2026-01-01T00:00:20Z',
                     completed_at='2026-01-01T00:01:20Z', labels=['macos-26'], conclusion='success'),
                dict(created_at='2026-01-01T00:00:10Z', started_at='2026-01-01T00:00:30Z',
                     completed_at='2026-01-01T00:01:00Z', labels=['ubuntu-latest'], conclusion='failure')]
        out = timing.actions_cost(jobs, run_created_at='2026-01-01T00:00:00Z')
        self.assertEqual(out['group_wall_seconds'], 80)
        self.assertEqual(out['summed_queue_seconds'], 30)
        self.assertEqual(out['summed_execution_seconds'], 90)
        self.assertEqual(out['runner_minutes'], 1.5)
        self.assertEqual(out['macos_runner_minutes'], 1)
        self.assertEqual(out['conclusions']['failure'], 1)
        jobs[0]['completed_at'] = None
        with self.assertRaises(ValueError):
            timing.actions_cost(jobs, run_created_at='2026-01-01T00:00:00Z')
        jobs[0]['completed_at'] = '2026-01-01T00:01:20Z'
        jobs[1]['conclusion'] = 'timed_out'
        self.assertEqual(timing.actions_cost(jobs, run_created_at='2026-01-01T00:00:00Z')['conclusions']['timed_out'], 1)
        jobs[1]['conclusion'] = 'unknown-private-value'
        with self.assertRaises(ValueError):
            timing.actions_cost(jobs, run_created_at='2026-01-01T00:00:00Z')


if __name__ == '__main__':
    unittest.main()
