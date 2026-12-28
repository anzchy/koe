"""Pure process mocks for the optional pilot, including abort cleanup."""
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools/ci'))
import fixture_processes as pilot


class BatchTests(unittest.TestCase):
    def test_worker_limits_invalid_inventory_and_boolean_counts_reject(self):
        for workers in (0, 3, -1, True, '2'):
            with self.assertRaises(ValueError):
                pilot.run_cases(['synthetic.Case.one'], workers=workers)
        for cases in ([], ['one'], ['synthetic.Case.one', 'synthetic.Case.one'], ['unsafe.Case.test\nsecret']):
            with self.assertRaises(ValueError):
                pilot.run_cases(cases)
        for row in ({'id': 'a', 'tests': True, 'exit_code': 0, 'skipped': 0},
                    {'id': 'a', 'tests': 1, 'exit_code': False, 'skipped': 0},
                    {'id': 'a', 'tests': 1, 'exit_code': 0, 'skipped': False}):
            self.assertFalse(pilot.summarize(['a'], [row])['passed'])

    def test_result_requires_finished_exactly_one_method_zero_skips(self):
        class Process:
            returncode = 0
            def communicate(self, **kwargs):
                return '', text
        for text, count, skipped in (
            ('Ran 1 test in 0.1s\nOK\n', 1, 0),
            ('Ran 1 test in 0.1s\nOK (skipped=1)\n', 1, 1),
            ('Ran 0 tests in 0.1s\nOK\n', 0, 0),
            ('Ran 2 tests in 0.1s\nOK\n', 0, 0),
            ('Ran 1 test in 0.1s\nunfinished', 0, 0)):
            row = pilot._result('a', Process(), 0)
            self.assertEqual((row['tests'], row['skipped']), (count, skipped))
        text = 'Ran 1 test in 0.1s\nFAILED (failures=1)\n'
        row = pilot._result('a', Process(), 0)
        self.assertEqual(row['exit_code'], 0)
        self.assertFalse(pilot.summarize(['a'], [row])['passed'])

    def test_spawn_failure_cleans_up_running_children(self):
        children = []
        class Process:
            def __init__(self, argv, **kwargs):
                if children:
                    raise OSError('synthetic spawn failed')
                self.killed = False; self.reaped = False; children.append(self)
            def poll(self): return None
            def kill(self): self.killed = True
            def communicate(self): self.reaped = True
        with self.assertRaises(OSError):
            pilot.run_cases(['synthetic.Case.one', 'synthetic.Case.two'], popen=Process)
        self.assertTrue(children[0].killed and children[0].reaped)

    def test_timeout_never_leaves_a_process_running(self):
        children = []
        class Process:
            def __init__(self, argv, **kwargs):
                self.killed = False; children.append(self)
            def communicate(self, **kwargs):
                if kwargs:
                    raise subprocess.TimeoutExpired('synthetic', 900)
                return '', ''
            def poll(self): return None
            def kill(self): self.killed = True
        with self.assertRaises(subprocess.TimeoutExpired):
            pilot.run_cases(['synthetic.Case.one', 'synthetic.Case.two'], popen=Process)
        self.assertTrue(all(p.killed for p in children))

    def test_cancel_kills_isolated_worker_group_including_native_grandchildren(self):
        class Process:
            pid = 123456
            def __init__(self, argv, **kwargs):
                self.options = kwargs
                if kwargs.get('start_new_session') is not True:
                    raise AssertionError('worker must own an isolated session')
            def communicate(self, **kwargs):
                if kwargs: raise KeyboardInterrupt()
                return '', ''
        with patch.object(pilot.os, 'killpg') as kill, self.assertRaises(KeyboardInterrupt):
            pilot.run_cases(['synthetic.Case.one'], popen=Process)
        kill.assert_called_once_with(123456, pilot.signal.SIGKILL)

    def test_pair_wall_clock_starts_before_first_worker_not_last_worker(self):
        class Process:
            returncode = 0
            def __init__(self, argv, **kwargs): pass
            def communicate(self, **kwargs): return '', 'Ran 1 test in 0.001s\nOK\n'
        with patch.object(pilot.time, 'monotonic', side_effect=(10, 11, 12, 13, 14, 15)):
            result = pilot.run_cases(['synthetic.Case.one', 'synthetic.Case.two'], popen=Process)
        self.assertTrue(result['passed'])
        self.assertEqual(result['wall_seconds'], 5)
        self.assertEqual([r['observed_elapsed_seconds'] for r in result['results']], [2, 2])


if __name__ == '__main__':
    unittest.main()
