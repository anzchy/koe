import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

import full_check as f


class Time:
    def __init__(self, effects=()):
        self.now, self.effects = 1000.0, list(effects)

    def clock(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds
        if self.effects:
            self.effects.pop(0)()


class LockTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / "check.lock"
        self.said = []

    def lock(self, owner, time, alive=lambda pid, born: True):
        return f.Lock(self.path, owner, clock=time.clock, sleep=time.sleep, alive=alive, report=self.said.append)

    def test_second_check_queues_and_starts_after_the_first_ends(self):
        time = Time()
        first, second = self.lock("first", time), self.lock("second", time)
        first.acquire(10)
        time.effects = [lambda: None, first.release]
        second.acquire(3600)
        self.assertEqual(json.loads(self.path.read_text())["owner"], "second")
        self.assertEqual(len(self.said), 1)
        self.assertIn("first", self.said[0])
        self.assertIn("waited 0s", self.said[0])

    def test_waiting_has_a_limit_and_leaves_the_holder_alone(self):
        time = Time()
        self.lock("first", time).acquire(10)
        with self.assertRaises(f.LockStop) as caught:
            self.lock("second", time).acquire(300)
        self.assertEqual(caught.exception.code, "LOCK_TIME_LIMIT")
        self.assertGreaterEqual(time.now, 1300)
        self.assertEqual(json.loads(self.path.read_text())["owner"], "first")

    def test_dead_holder_stops_the_queue_and_is_not_replaced(self):
        time = Time()
        self.lock("first", time).acquire(10)
        before = self.path.read_text()
        with self.assertRaises(f.LockStop) as caught:
            self.lock("second", time, alive=lambda *_: False).acquire(300)
        self.assertEqual(caught.exception.code, "LOCK_HOLDER_GONE")
        self.assertIn("first", str(caught.exception))
        self.assertEqual((time.now, self.path.read_text()), (1000.0, before))

    def test_holder_that_ends_normally_while_being_looked_at_is_not_called_gone(self):
        time = Time()
        first = self.lock("first", time)
        first.acquire(10)

        def ends(*_):
            first.release()
            return False
        self.lock("second", time, alive=ends).acquire(300)
        self.assertEqual(json.loads(self.path.read_text())["owner"], "second")

    def test_reused_process_number_is_not_the_holder(self):
        self.assertTrue(f.process_alive(os.getpid(), f.process_born(os.getpid())))
        self.assertFalse(f.process_alive(os.getpid(), "another start time"))

    def test_unreadable_lock_is_reported_and_kept(self):
        self.path.write_text("{")
        with self.assertRaises(f.LockStop) as caught:
            self.lock("second", Time()).acquire(0)
        self.assertEqual(caught.exception.code, "LOCK_UNREADABLE")
        self.assertEqual(self.path.read_text(), "{")

    def test_release_never_removes_the_lock_of_someone_else(self):
        time = Time()
        first, second = self.lock("first", time), self.lock("second", time)
        first.acquire(0)
        second.release()
        self.assertTrue(self.path.exists())

    def test_clearing_needs_the_shown_token_and_a_dead_holder(self):
        time = Time()
        self.lock("first", time).acquire(0)
        token = json.loads(self.path.read_text())["token"]
        for alive, given in ((True, token), (False, "wrong")):
            with self.subTest(alive=alive), self.assertRaises(f.LockStop):
                self.lock("me", time, alive=lambda *_: alive).clear(given)
        self.lock("me", time, alive=lambda *_: False).clear(token)
        self.assertFalse(self.path.exists())

    def test_command_runs_under_the_lock_and_gives_it_back_on_failure(self):
        lock = self.lock("me", Time())
        code = ("import json,pathlib,sys;"
                "sys.exit(7 if json.loads(pathlib.Path(sys.argv[1]).read_text())['child'] is not None else 1)")
        wait = "import time,pathlib,sys\nwhile '\"child\": null' in pathlib.Path(sys.argv[1]).read_text(): time.sleep(0.01)\n"
        self.assertEqual(f.run_locked(lock, 0, [sys.executable, "-c", wait + code, str(self.path)], self.temp.name), 7)
        self.assertFalse(self.path.exists())

    def test_command_that_cannot_start_gives_the_lock_back(self):
        with self.assertRaises(OSError):
            f.run_locked(self.lock("me", Time()), 0, [str(Path(self.temp.name) / "absent")], self.temp.name)
        self.assertFalse(self.path.exists())


class BaselineTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def write(self, run, check, names, file="execution-swift-testing.xml"):
        folder = self.root / run / (check + "-xunit")
        folder.mkdir(parents=True, exist_ok=True)
        cases = "".join('<testcase classname="KoeAppTests.CardTests" name="%s"/>' % name for name in names)
        (folder / file).write_text("<testsuites><testsuite>%s</testsuite></testsuites>" % cases)
        return self.root / run

    def test_lost_test_is_named_and_new_ones_are_allowed(self):
        old = self.write("old", "koe-app-tests", ["one()", "two(value:)"])
        new = self.write("new", "koe-app-tests", ["one()", "three()"])
        self.assertEqual(f.lost_tests(old, new), ["koe-app-tests: KoeAppTests.CardTests/two"])

    def test_whole_suite_that_did_not_run_is_lost(self):
        old = self.write("old", "cli-tests", ["one()"])
        self.write("new", "koe-app-tests", ["one()"])
        self.assertEqual(f.lost_tests(old, self.root / "new"), ["cli-tests: KoeAppTests.CardTests/one"])

    def test_baseline_without_tests_is_an_error_not_a_pass(self):
        (self.root / "empty").mkdir()
        with self.assertRaises(ValueError):
            f.lost_tests(self.root / "empty", self.root / "empty")


if __name__ == "__main__":
    unittest.main()
