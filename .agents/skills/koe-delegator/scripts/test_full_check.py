import argparse
import contextlib
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import full_check as f
import processes

REAL_POPEN = subprocess.Popen


def plain_signals():
    """A shell job or nohup may have started these tests with some signals ignored."""
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, signal.SIG_DFL)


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

    def test_start_time_does_not_depend_on_the_time_zone(self):
        seen = set()
        for zone in ("UTC", "Asia/Tokyo", "America/New_York"):
            with mock.patch.dict(os.environ, TZ=zone):
                seen.add(f.process_born(os.getpid()))
        self.assertEqual(len(seen), 1)
        self.assertTrue(seen.pop())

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


class InterruptedTests(unittest.TestCase):
    """Real processes. Only numbers written down by these tests are signalled."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.path, self.mark = self.root / "check.lock", self.root / "pid"
        self.tools = Path(f.__file__).parent

    def until(self, ready, what, limit=30):
        ends = time.monotonic() + limit
        while not ready():
            self.assertLess(time.monotonic(), ends, what)
            time.sleep(0.01)

    def start(self, *argv, grace=None, settle=None):
        """full_check.py exec; `grace` and `settle` shorten its patience."""
        code = ("import sys; sys.path.insert(0, %r); import full_check as f; f.GRACE = %r or f.GRACE; f.SETTLE = %r or f.SETTLE; f.LEFT_GRACE = 2; sys.exit(f.main())"
                % (str(self.tools), grace, settle))
        tool = subprocess.Popen([sys.executable, "-B", "-c", code, "--lock", str(self.path), "exec", "--", *argv],
                                cwd=self.root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, preexec_fn=plain_signals)
        self.addCleanup(tool.stdout.close)
        self.addCleanup(lambda: tool.poll() is None and tool.kill())
        self.until(self.mark.exists, "the command did not start")
        return tool, int(self.mark.read_text())

    def script(self, name, text):
        (self.root / name).write_text("import os, pathlib, signal, subprocess, sys, time\n"
                                      "def mark(pid):\n    p = pathlib.Path(%r); q = p.with_suffix('.new'); q.write_text(str(pid)); q.replace(p)\n"
                                      % str(self.mark) + text)
        return [sys.executable, "-B", str(self.root / name)]

    @staticmethod
    def running(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def test_term_restores_the_file_and_ends_the_tests_before_the_lock_is_given_back(self):
        repo = self.root / "repo"
        repo.mkdir()
        (repo / "code.py").write_text("V = 1\n")
        # Ends a second after TERM, so that a lock given back too early is seen.
        self.script("slow.py", "def end(*_):\n    time.sleep(1); sys.exit(1)\nsignal.signal(signal.SIGTERM, end)\nmark(os.getpid())\ntime.sleep(50)\n")
        (repo / "test_code.py").write_text(
            "import pathlib, os, sys, unittest\nclass T(unittest.TestCase):\n    def test_value(self):\n"
            "        if 'V = 2' in pathlib.Path('code.py').read_text():\n            os.execv(sys.executable, [sys.executable, '-B', %r])\n"
            % str(self.root / "slow.py"))
        for args in (["init", "-q"], ["config", "user.name", "t"], ["config", "user.email", "t@example.invalid"],
                     ["config", "commit.gpgsign", "false"], ["add", "."], ["commit", "-qm", "base"], ["checkout", "-q", "--detach"]):
            subprocess.run(["git", "-C", str(repo), *args], check=True)
        spec = self.root / "controls.json"
        spec.write_text(json.dumps([dict(id="v", file="code.py", old="V = 1", new="V = 2", must_fail=["test_value"],
                                         command="python3 -B -m unittest discover -s . -p test_code.py -v")]))
        tool, test = self.start(sys.executable, "-B", str(self.tools / "red_controls.py"), "run", str(spec),
                                "--worktree", str(repo), "--out", str(self.root / "out"))
        self.assertEqual((repo / "code.py").read_text(), "V = 2\n")
        self.assertNotEqual(os.getpgid(test), json.loads(self.path.read_text())["child"])
        tool.send_signal(signal.SIGTERM)
        self.until(lambda: not self.path.exists(), "the lock was not given back")
        self.assertEqual((repo / "code.py").read_text(), "V = 1\n")
        self.assertFalse(self.running(test))
        self.assertEqual(tool.wait(20), 128 + signal.SIGTERM)

    def broken_file(self, test_body):
        """A repository whose test runs `test_body` once the code is broken, and a red_controls.py that cannot write it back."""
        repo = self.root / "repo"
        repo.mkdir()
        (repo / "code.py").write_text("V = 1\n")
        body = self.script("body.py", test_body)
        for args in (["init", "-q"], ["config", "user.name", "t"], ["config", "user.email", "t@example.invalid"],
                     ["config", "commit.gpgsign", "false"], ["add", "."], ["commit", "-qm", "base"], ["checkout", "-q", "--detach"]):
            subprocess.run(["git", "-C", str(repo), *args], check=True)
        spec = self.root / "controls.json"
        spec.write_text(json.dumps([dict(id="v", file="code.py", old="V = 1", new="V = 2", must_fail=True,
                                         command="if grep -q 'V = 2' code.py; then exec %s; fi" % " ".join(body))]))
        code = ("import errno, pathlib, sys; sys.path.insert(0, %r); import red_controls as r\n"
                "write = pathlib.Path.write_bytes\n"
                "def full(path, data):\n"
                "    if data == b'V = 1\\n': raise OSError(errno.ENOSPC, 'No space left on device')\n"
                "    return write(path, data)\n"
                "pathlib.Path.write_bytes = full\nsys.exit(r.main())") % str(self.tools)
        return repo, [sys.executable, "-B", "-c", code, "run", str(spec), "--worktree", str(repo), "--out", str(self.root / "out")]

    def check_kept_for_a_broken_file(self, repo):
        self.assertEqual((repo / "code.py").read_text(), "V = 2\n")
        self.assertTrue(self.path.exists(), "the lock was given back while the code is still broken")
        self.assertIn("could not restore", json.loads(self.path.read_text())["note"])
        self.assertEqual(json.loads((self.root / "out/result.json").read_text())["status"], "NOT_RESTORED")

    def test_interrupted_control_that_cannot_restore_the_file_keeps_the_lock(self):
        repo, argv = self.broken_file("mark(os.getpid())\ntime.sleep(50)\n")
        tool, test = self.start(*argv)
        tool.send_signal(signal.SIGTERM)
        self.assertEqual(tool.wait(20), 128 + signal.SIGTERM)
        self.assertFalse(self.running(test))
        self.check_kept_for_a_broken_file(repo)
        self.assertIn("code.py", tool.stdout.read())

    def test_finished_control_that_cannot_restore_the_file_keeps_the_lock(self):
        repo, argv = self.broken_file("mark(os.getpid())\nsys.exit(1)\n")
        tool, _ = self.start(*argv)
        self.assertEqual(tool.wait(20), processes.NOT_RESTORED)
        self.check_kept_for_a_broken_file(repo)

    def test_command_that_has_to_be_killed_keeps_the_lock_and_says_why(self):
        tool, command = self.start(*self.script("deaf.py", "signal.signal(signal.SIGTERM, signal.SIG_IGN)\nmark(os.getpid())\ntime.sleep(50)\n"), grace=0.5)
        tool.send_signal(signal.SIGTERM)
        self.assertEqual(tool.wait(20), 128 + signal.SIGTERM)
        self.assertFalse(self.running(command))
        self.assertIn("LOCK_KEPT", tool.stdout.read())
        with self.assertRaises(f.LockStop) as caught:
            f.Lock(self.path, "next").acquire(0)
        self.assertEqual(caught.exception.code, "LOCK_HOLDER_GONE")
        self.assertIn("could not undo its changes", str(caught.exception))

    def test_process_left_in_another_group_keeps_the_lock_and_is_named(self):
        tool, left = self.start(*self.script("leaves.py",
            "mark(subprocess.Popen(['sleep', '50'], start_new_session=True).pid)\ntime.sleep(50)\n"), grace=0.5)
        self.addCleanup(lambda: self.running(left) and os.kill(left, signal.SIGKILL))
        tool.send_signal(signal.SIGHUP)
        self.assertEqual(tool.wait(20), 128 + signal.SIGHUP)
        self.assertTrue(self.path.exists(), "the lock was given back")
        self.assertIn(str(left), json.loads(self.path.read_text())["note"])

    def test_command_killed_from_outside_keeps_the_lock(self):
        tool, command = self.start(*self.script("plain.py", "mark(os.getpid())\ntime.sleep(50)\n"), grace=0.5)
        os.kill(command, signal.SIGKILL)
        tool.wait(20)
        self.assertTrue(self.path.exists(), "the lock was given back")
        self.assertIn("could not undo its changes", json.loads(self.path.read_text())["note"])

    def end_later(self, pid):
        """A process the test itself had started, in case the tool leaves it running."""
        self.addCleanup(lambda: self.running(pid) and os.kill(pid, signal.SIGKILL))

    def check_past_its_limit(self, leaves):
        """check.py with one check that starts a process and then hangs until the limit."""
        hangs = self.script("hangs.py", leaves + "time.sleep(50)\n")
        return [sys.executable, "-B", "-c", (
            "import functools, sys; sys.path.insert(0, %r); import check\n"
            "plan = dict(repo=%r, status='ready', apple='not_applicable', checks=[check.command('hangs', %r)])\n"
            "result = check.real_run(plan, run=functools.partial(check.invoke, timeout=3))\n"
            "assert result['checks'][0]['reason'] == 'check_execution_failed', result\n"
            "sys.exit(0 if result['status'] == 'passed' else 1)\n") % (str(self.tools), str(self.root), hangs)]

    def test_check_past_its_limit_is_ended_before_the_lock_is_given_back(self):
        # Ends a second after TERM, so that a lock given back too early is seen.
        slow = self.script("slow.py", "def end(*_):\n    time.sleep(1); sys.exit(1)\nsignal.signal(signal.SIGTERM, end)\nmark(os.getpid())\ntime.sleep(50)\n")
        tool, left = self.start(*self.check_past_its_limit("subprocess.Popen(%r)\n" % slow), settle=0.5)
        self.end_later(left)
        self.until(lambda: not self.path.exists(), "the lock was not given back")
        self.assertFalse(self.running(left), "the lock was given back first")
        self.assertEqual(tool.wait(20), 1)

    def test_check_past_its_limit_with_a_process_in_another_group_keeps_the_lock(self):
        tool, left = self.start(*self.check_past_its_limit(
            "mark(subprocess.Popen(['sleep', '50'], start_new_session=True).pid)\n"), settle=0.5)
        self.end_later(left)
        self.assertEqual(tool.wait(40), 1)
        self.assertTrue(self.path.exists(), "the lock was given back")
        self.assertIn(str(left), json.loads(self.path.read_text())["note"])
        self.assertTrue(self.running(left), "a process outside the command's group was signalled")

    def test_red_control_past_its_limit_ends_the_run_and_keeps_the_lock(self):
        repo = self.root / "repo"
        repo.mkdir()
        (repo / "code.py").write_text("V = 1\n")
        hangs = self.script("hangs.py", "if 'V = 2' in pathlib.Path('code.py').read_text():\n"
                            "    mark(subprocess.Popen(['sleep', '50'], start_new_session=True).pid)\n    time.sleep(50)\n"
                            "sys.exit('V = 3' in pathlib.Path('code.py').read_text())\n")
        for args in (["init", "-q"], ["config", "user.name", "t"], ["config", "user.email", "t@example.invalid"],
                     ["config", "commit.gpgsign", "false"], ["add", "."], ["commit", "-qm", "base"], ["checkout", "-q", "--detach"]):
            subprocess.run(["git", "-C", str(repo), *args], check=True)
        spec = self.root / "controls.json"
        spec.write_text(json.dumps([dict(id=name, file="code.py", old="V = 1", new=new, must_fail=True, command=" ".join(hangs))
                                    for name, new in (("hangs", "V = 2"), ("next", "V = 3"))]))
        code = "import sys; sys.path.insert(0, %r); import red_controls as r; r.GRACE = 0.5; sys.exit(r.main())" % str(self.tools)
        tool, left = self.start(sys.executable, "-B", "-c", code, "run", str(spec), "--worktree", str(repo),
                                "--out", str(self.root / "out"), "--timeout", "3", settle=0.5)
        self.end_later(left)
        self.assertEqual(tool.wait(40), 4)
        self.assertTrue(self.path.exists(), "the lock was given back")
        self.assertIn(str(left), json.loads(self.path.read_text())["note"])
        self.assertEqual((repo / "code.py").read_text(), "V = 1\n")
        result = json.loads((self.root / "out/result.json").read_text())
        self.assertEqual((result["status"], [row["id"] for row in result["controls"]]), ("PROCESSES_LEFT", ["hangs"]))
        self.assertIn(str(left), result["controls"][0]["detail"])
        self.assertFalse((self.root / "out/next.log").exists(), "the next control was started")

    def test_helper_that_ends_by_itself_after_a_failure_does_not_keep_the_lock(self):
        helper = self.script("helper.py", "time.sleep(2)\npathlib.Path('finished').write_text('')\n")
        tool, _ = self.start(*self.script("fails.py",
            "subprocess.Popen(%r)\nsubprocess.Popen(%r, start_new_session=True)\nmark(os.getpid())\nsys.exit(7)\n" % (helper, ["sleep", "1"])))
        self.assertEqual(tool.wait(20), 7)
        self.assertTrue((self.root / "finished").exists(), "the helper was not waited for")
        self.assertFalse(self.path.exists())

    def test_successful_command_gives_the_lock_back_at_once(self):
        tool, left = self.start(*self.script("fine.py", "mark(subprocess.Popen(['sleep', '50']).pid)\n"), settle=0.5)
        self.end_later(left)
        self.assertEqual(tool.wait(20), 0)
        self.assertFalse(self.path.exists())
        self.assertTrue(self.running(left))

    def test_signal_while_leftovers_are_awaited_is_not_lost(self):
        tool, left = self.start(*self.script("fails.py", "mark(subprocess.Popen(['sleep', '50']).pid)\nsys.exit(7)\n"))
        self.end_later(left)
        command = json.loads(self.path.read_text())["child"]
        self.until(lambda: not self.running(command), "the command did not end")
        time.sleep(0.5)
        tool.send_signal(signal.SIGTERM)
        self.assertEqual(tool.wait(20), 128 + signal.SIGTERM)
        self.assertFalse(self.running(left))
        self.assertFalse(self.path.exists())


class FamilyTests(unittest.TestCase):
    def test_number_of_an_ended_group_may_belong_to_someone_else(self):
        tables = [{7: (1, 7, "a"), 8: (7, 8, "a")}, {8: (1, 8, "a")}, {8: (1, 8, "a"), 7: (1, 7, "later")}]
        with mock.patch.object(processes, "processes", side_effect=tables):
            family = processes.Family(7)
            self.assertEqual([family.running() for _ in tables], [[7, 8], [8], [8]])
        self.assertFalse(family.in_group, "the other group would be signalled")


class ResultTests(unittest.TestCase):
    """PASS needs the result file of this run; exit code 0 alone is not enough."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()

    def check(self, repo, *options):
        args = argparse.Namespace(repo=repo, name="result-test-%d" % os.getpid(), baseline=None, profile="skills", wait=0, options=list(options))
        shown = io.StringIO()
        with contextlib.redirect_stdout(shown):
            code = f.check(args, f.Lock(self.root / "check.lock", "me", report=lambda *_: None))
        return code, shown.getvalue().split()[:2]

    def test_plan_or_query_is_not_a_passed_check(self):
        # The real check.py: both options end with 0 and run no check.
        repo = Path(f.__file__).resolve().parents[4]
        for option in ("--plan-only", "--plan", "--requires-retention-helper"):
            with self.subTest(option), mock.patch.object(f.subprocess, "Popen", side_effect=self.quiet):
                self.assertEqual(self.check(repo, option), (1, ["FULL_CHECK", "NOT_RUN"]))

    def quiet(self, argv, **options):
        return REAL_POPEN(argv, **{"stdout": subprocess.DEVNULL, **options})

    def test_only_a_written_and_passed_result_is_a_pass(self):
        good = dict(status="passed", checks=[dict(name="a", status="passed")])
        for text, code, word in ((json.dumps(good), 0, "PASS"), (None, 1, "NOT_RUN"), ("{", 1, "NOT_RUN"), ("[]", 1, "NOT_RUN"),
                                 (json.dumps(dict(good, status="ready")), 1, "FAIL"), (json.dumps(dict(good, status="failed")), 1, "FAIL"),
                                 (json.dumps(dict(good, checks=[])), 1, "FAIL")):
            def ran(_lock, _wait, argv, _repo, text=text):
                output = Path(argv[argv.index("--output") + 1])
                output.parent.mkdir(parents=True, exist_ok=True)
                output.unlink(missing_ok=True)
                if text is not None:
                    output.write_text(text)
                return 0
            with self.subTest(text), mock.patch.object(f, "run_locked", ran), mock.patch.object(f.Path, "exists", return_value=False):
                self.assertEqual(self.check(self.root), (code, ["FULL_CHECK", word]))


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
