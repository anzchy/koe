import contextlib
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

import red_controls as r

PACKAGE = '''let package = Package(name: "%s", dependencies: [%s])'''
GUARD = "func allowed(_ n: Int) -> Bool { n > 0 }\nlet limit = 3\nlet other = 3\n"


def plain_signals():
    """A shell job or nohup may have started these tests with some signals ignored."""
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, signal.SIG_DFL)


class RepoCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve() / "repo"
        self.out = Path(self.temp.name) / "out"
        for name, needs in (("KoeKit", ""), ("KoeApp", '.package(path: "../KoeKit")'), ("KoeProbe", '.package(path: "../KoeKit")')):
            self.write("apps/apple/%s/Package.swift" % name, PACKAGE % (name, needs))
        self.write("apps/apple/KoeKit/Sources/Guard.swift", GUARD)
        self.write("apps/apple/KoeApp/Sources/Card.swift", "let shown = true\n")
        self.write("apps/apple/KoeKit/Tests/KoeKitTests/GuardTests.swift",
                   "@Test func refusesZero() {}\n@Test(arguments: [1, 2])\nfunc acceptsPositive(n: Int) {}\nfunc helper() {}\n")
        self.write("apps/apple/KoeApp/Tests/CardTests.swift", "@Test func cardIsRefused() {}\n")
        self.write("apps/apple/KoeProbe/Tests/ProbeTests.swift", "@Test func probeStops() {}\n")
        self.write("tests/test_tool.py", "def test_refuses(self): pass\n")
        self.write("tests/test_other.py", "def test_elsewhere(self): pass\n")
        for args in (["init", "-q"], ["config", "user.name", "t"], ["config", "user.email", "t@example.invalid"],
                     ["config", "commit.gpgsign", "false"], ["add", "."], ["commit", "-qm", "base"], ["checkout", "-q", "--detach"]):
            subprocess.run(["git", "-C", str(self.root), *args], check=True)
        self.calls = []

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def item(self, **changes):
        value = dict(id="zero", file="apps/apple/KoeKit/Sources/Guard.swift", old="n > 0", new="n >= 0",
                     package="KoeKit", must_fail=["refusesZero"])
        value.update(changes)
        return {k: v for k, v in value.items() if v is not None}

    def problems(self, *items):
        return r.load(list(items), self.root)[1]


class SpecTests(RepoCase):
    def test_good_controls_for_every_package_and_python_are_accepted(self):
        python = "python3 -B -m unittest discover -s tests -p test_tool.py -v"
        self.assertEqual(self.problems(
            self.item(), self.item(id="app", package="KoeApp", must_fail=["cardIsRefused"]),
            self.item(id="probe", package="apps/apple/KoeProbe", must_fail=["probeStops"]),
            self.item(id="arguments", must_fail=["acceptsPositive"]),
            self.item(id="python", package=None, command=python, must_fail=["test_refuses"]),
            self.item(id="any", package=None, command="make check", must_fail=True)), [])

    def test_missing_old_and_file_are_reported_together(self):
        text = "\n".join(self.problems(self.item(id="a", old=None), self.item(id="b", file=None), self.item(id="c", new=None)))
        for part in ("a: missing old", "b: missing file", "c: missing new"):
            self.assertIn(part, text)

    def test_app_test_handed_to_koekit_is_refused_before_running(self):
        found = self.problems(self.item(must_fail=["cardIsRefused"]))
        self.assertEqual(found, ["zero: test cardIsRefused is in KoeApp, not in KoeKit"])

    def test_same_mistake_inside_a_command_is_refused(self):
        command = "swift test --package-path apps/apple/KoeKit --filter cardIsRefused"
        found = self.problems(self.item(package=None, command=command, must_fail=["cardIsRefused"]))
        self.assertEqual(found, ["zero: test cardIsRefused is in KoeApp, not in KoeKit"])

    def test_source_the_package_does_not_build_is_refused(self):
        found = self.problems(self.item(file="apps/apple/KoeApp/Sources/Card.swift", old="true", new="false"))
        self.assertEqual(found, ["zero: KoeKit does not build apps/apple/KoeApp/Sources/Card.swift"])

    def test_old_must_be_there_exactly_once_or_as_often_as_stated(self):
        self.assertIn("found 2 times", "\n".join(self.problems(self.item(old="= 3", new="= 4"))))
        self.assertIn("found 0 times", "\n".join(self.problems(self.item(old="absent"))))
        self.assertEqual(self.problems(self.item(old="= 3", new="= 4", count=2)), [])

    def test_unknown_test_and_helper_are_not_tests(self):
        self.assertEqual(self.problems(self.item(must_fail=["nothing", "helper"])),
                         ["zero: no test named nothing", "zero: no test named helper"])

    def test_python_test_outside_the_command_is_refused(self):
        found = self.problems(self.item(package=None, command="python3 -m unittest discover -s tests -p test_tool.py -v",
                                        must_fail=["test_elsewhere"]))
        self.assertEqual(found, ["zero: test_elsewhere is in tests/test_other.py, which the command does not run"])

    def test_several_edits_are_checked_in_order(self):
        path = "apps/apple/KoeKit/Sources/Guard.swift"
        edits = [dict(file=path, old="n > 0", new="n > 1"), dict(file=path, old="n > 1", new="true")]
        self.assertEqual(self.problems(self.item(file=None, old=None, new=None, edits=edits)), [])
        edits[1]["old"] = "n > 0"
        self.assertIn("edit 2", self.problems(self.item(file=None, old=None, new=None, edits=edits))[0])

    def test_unsafe_or_useless_entries_are_refused(self):
        for change, text in ((dict(file="../x"), "inside the repository"), (dict(new="n > 0"), "changes nothing"),
                             (dict(must_fail=[]), "must_fail"), (dict(package=None), "package or command"),
                             (dict(must_fail=True), "must_fail"), (dict(id="a/b"), "id"), (dict(filtr="x"), "unknown field filtr"),
                             (dict(package="KoeNone"), "no package")):
            with self.subTest(change):
                self.assertIn(text, "\n".join(self.problems(self.item(**change))))
        self.assertIn("used twice", "\n".join(self.problems(self.item(), self.item())))
        self.assertEqual(r.load([], self.root)[1], ["the file lists no controls"])


class RunTests(RepoCase):
    def swift(self, log, code):
        return code, log

    def go(self, results, items=None):
        """results: log and code for the baseline, then for each control."""
        queue = list(results)

        def run(argv, cwd, log, timeout):
            self.calls.append((argv, (self.root / "apps/apple/KoeKit/Sources/Guard.swift").read_text()))
            self.assertTrue(queue, "one run too many")
            text, code = queue.pop(0)
            Path(log).write_text(text)
            return code
        controls, problems = r.load(items or [self.item()], self.root)
        self.assertEqual(problems, [])
        return r.execute(controls, self.root, self.out, run=run, report=lambda *_: None)

    PASSED = "✔ Test refusesZero() passed after 0.01 seconds.\n✔ Test run with 1 test in 0 suites passed after 0.01 seconds.\n"
    FAILED = "✘ Test refusesZero() failed after 0.01 seconds with 1 issue.\n✘ Test run with 1 test in 0 suites failed after 0.01 seconds with 1 issue.\n"

    def test_expected_failure_is_red_and_the_file_is_restored(self):
        result = self.go([(self.PASSED, 0), (self.FAILED, 1)])
        self.assertEqual((result["status"], result["controls"][0]["status"]), ("ALL_RED", "RED"))
        self.assertIn("n > 0", self.calls[0][1])
        self.assertIn("n >= 0", self.calls[1][1])
        self.assertEqual((self.root / "apps/apple/KoeKit/Sources/Guard.swift").read_text(), GUARD)
        self.assertEqual(json.loads((self.out / "result.json").read_text())["status"], "ALL_RED")

    def test_three_kinds_of_bad_result_are_told_apart(self):
        compile_error = "Guard.swift:1:2: error: cannot find 'x' in scope\n"
        for log, code, status in ((self.PASSED, 0, "NOT_RED"), (compile_error, 1, "BUILD_ERROR"),
                                  ("", None, "TIMEOUT"), ("Fatal error\n", 1, "NO_TEST_RUN")):
            with self.subTest(status):
                self.out = self.out.with_name(status)
                result = self.go([(self.PASSED, 0), (log, code)])
                self.assertEqual((result["status"], result["controls"][0]["status"]), ("NOT_ALL_RED", status))

    def test_another_test_failing_does_not_count(self):
        log = self.PASSED + "✘ Test acceptsPositive(n:) failed after 0.01 seconds with 1 issue.\n"
        result = self.go([(self.PASSED, 0), (log, 1)])
        self.assertEqual((result["controls"][0]["status"], result["controls"][0]["missing"]), ("NOT_RED", ["refusesZero"]))

    def test_failing_baseline_runs_no_control(self):
        result = self.go([(self.FAILED, 1)])
        self.assertEqual((result["status"], len(self.calls)), ("BASELINE_FAILED", 1))

    def test_baseline_in_which_the_test_did_not_run_is_not_a_pass(self):
        result = self.go([("✔ Test run with 0 tests in 0 suites passed after 0.01 seconds.\n", 0)])
        self.assertEqual(result["status"], "BASELINE_FAILED")
        self.assertIn("refusesZero", result["baseline"][0]["not_run"])

    def test_python_import_error_is_not_red(self):
        command = "python3 -B -m unittest discover -s tests -p test_tool.py -v"
        item = self.item(package=None, command=command, must_fail=["test_refuses"])
        good = "test_refuses (test_tool.T.test_refuses) ... ok\n\nRan 1 test in 0.001s\n\nOK\n"
        broken = "ERROR: test_tool (unittest.loader._FailedTest.test_tool)\nImportError: Failed to import test module\nTraceback\nRan 1 test in 0.1s\n"
        raised = "ERROR: test_refuses (test_tool.T.test_refuses)\nTraceback\nKeyError: 'x'\nRan 1 test in 0.1s\n"
        red = "FAIL: test_refuses (test_tool.T.test_refuses)\nTraceback\nAssertionError: 1\nRan 1 test in 0.1s\n"
        for log, status in ((broken, "BUILD_ERROR"), (raised, "RAISED"), (red, "RED")):
            with self.subTest(status):
                self.out = self.out.with_name(status)
                self.assertEqual(self.go([(good, 0), (log, 1)], [item])["controls"][0]["status"], status)

    def test_command_without_test_names_that_did_not_start_is_not_red(self):
        item = self.item(package=None, command="make check", must_fail=True)
        cases = (("  File \"x.py\", line 1\n    print(1\nSyntaxError: '(' was never closed\n", 1, "BUILD_ERROR"),
                 ("x.sh: line 3: syntax error near unexpected token `fi'\n", 2, "BUILD_ERROR"),
                 ("bash: x: command not found\n", 127, "NOT_STARTED"), ("bash: x: Permission denied\n", 126, "NOT_STARTED"),
                 ("python3: can't open file 'x.py'\n", 2, "NOT_STARTED"), ("python3: No module named x\n", 1, "NOT_STARTED"),
                 ("", -9, "ENDED_BY_SIGNAL"), ("bash: line 1: 7 Killed: 9\n", 137, "ENDED_BY_SIGNAL"),
                 ("checked: 1 is wrong\n", 1, "RED"), ("checked: 1 is wrong\n", 255, "RED"))
        for number, (log, code, status) in enumerate(cases):
            with self.subTest(log):
                self.out = self.out.with_name("plain%d" % number)
                self.assertEqual(self.go([("fine\n", 0), (log, code)], [item])["controls"][0]["status"], status)
        self.out = self.out.with_name("same")
        shown = "SyntaxError: shown by a passing check\n"
        self.assertEqual(self.go([(shown, 0), (shown + "1 is wrong\n", 1)], [item])["controls"][0]["status"], "RED")

    def test_raised_or_killed_named_test_is_not_red_whatever_else_failed(self):
        command = "python3 -B -m unittest discover -s tests -p test_tool.py -v"
        item = self.item(package=None, command=command, must_fail=["test_refuses"])
        good = "test_refuses (test_tool.T.test_refuses) ... ok\n\nRan 1 test in 0.001s\n\nOK\n"
        red = "FAIL: test_refuses (test_tool.T.test_refuses)\nTraceback\nAssertionError: 1\n"
        ended = "Ran 2 tests in 0.1s\n"
        raised = "ERROR: test_refuses (test_tool.T.test_refuses)\nTraceback\nKeyError: 'x'\n"
        other = "FAIL: test_other (test_tool.T.test_other)\nTraceback\nAssertionError: 1\n"
        set_up = "ERROR: setUpClass (test_tool.U)\nTraceback\nKeyError: 'x'\n"
        for number, (log, code, status) in enumerate((
                (raised + other + ended, 1, "RAISED"), (red + set_up + ended, 1, "RAISED"), (red + ended, 1, "RED"),
                (red, -9, "ENDED_BY_SIGNAL"), (red, 137, "ENDED_BY_SIGNAL"), (red, 143, "ENDED_BY_SIGNAL"))):
            with self.subTest(number):
                self.out = self.out.with_name("named%d" % number)
                result = self.go([(good, 0), (log, code)], [item])
                self.assertEqual(result["controls"][0]["status"], status)
                self.assertEqual(result["status"], "ALL_RED" if status == "RED" else "NOT_ALL_RED")
        self.out = self.out.with_name("swift")
        self.assertEqual(self.go([(self.PASSED, 0), (self.FAILED, 137)])["controls"][0]["status"], "ENDED_BY_SIGNAL")

    def test_real_syntax_error_in_a_plain_command_is_not_red(self):
        self.write("plain.py", "print(1)\n")
        subprocess.run(["git", "-C", str(self.root), "add", "."], check=True)
        subprocess.run(["git", "-C", str(self.root), "commit", "-qm", "plain"], check=True)
        item = self.item(package=None, command="%s -B plain.py" % sys.executable, file="plain.py", old="print(1)", new="print(1", must_fail=True)
        controls, problems = r.load([item], self.root)
        self.assertEqual(problems, [])
        self.assertEqual(r.execute(controls, self.root, self.out, report=lambda *_: None)["controls"][0]["status"], "BUILD_ERROR")

    def test_plain_command_that_is_really_killed_is_not_red(self):
        broken = "grep -q 'n >= 0' apps/apple/KoeKit/Sources/Guard.swift"
        for name, command in (("itself", "if %s; then kill -9 $$; fi"), ("child", "if %s; then bash -c 'kill -9 $$'; exit $?; fi")):
            with self.subTest(name):
                controls, problems = r.load([self.item(package=None, command=command % broken, must_fail=True)], self.root)
                self.assertEqual(problems, [])
                result = r.execute(controls, self.root, self.out.with_name(name), report=lambda *_: None)
                self.assertEqual((result["status"], result["controls"][0]["status"]), ("NOT_ALL_RED", "ENDED_BY_SIGNAL"))

    def test_signal_while_a_test_past_its_limit_is_stopped_is_not_lost(self):
        guard, mark = self.root / "apps/apple/KoeKit/Sources/Guard.swift", self.root.parent / "stopping"
        # Writes the mark when the tool stops it, then ignores TERM for a while.
        text = ("trap 'touch %s; sleep 2; exit 1' TERM; if grep -q 'n >= 0' apps/apple/KoeKit/Sources/Guard.swift; "
                "then while true; do sleep 0.1; done; fi" % mark)
        spec, out = self.root.parent / "controls.json", self.root.parent / "out"
        spec.write_text(json.dumps([self.item(id=name, package=None, command=text, must_fail=True) for name in ("first", "second")]))
        tool = subprocess.Popen([sys.executable, "-B", r.__file__, "run", str(spec), "--worktree", str(self.root),
                                 "--out", str(out), "--timeout", "2"], stdout=subprocess.DEVNULL, preexec_fn=plain_signals)
        self.addCleanup(lambda: tool.poll() is None and tool.kill())
        ends = time.monotonic() + 20
        while not mark.exists():
            self.assertLess(time.monotonic(), ends, "the limit was not reached")
            time.sleep(0.02)
        tool.send_signal(signal.SIGTERM)
        self.assertEqual(tool.wait(20), 128 + signal.SIGTERM)
        self.assertEqual(guard.read_text(), GUARD)
        self.assertFalse((out / "second.log").exists(), "the next control was started")

    def test_processes_left_in_the_baseline_run_no_control(self):
        def run(*_):
            raise r.ProcessesLeft("still running: process 1")
        result = r.execute(r.load([self.item()], self.root)[0], self.root, self.out, run=run, report=lambda *_: None)
        self.assertEqual((result["status"], result["baseline"][0]["status"], result["controls"]), ("PROCESSES_LEFT", "PROCESSES_LEFT", []))

    def test_closing_the_terminal_or_stopping_it_restores_the_file(self):
        """Real processes: the tests must be gone and the file whole for each way to stop."""
        guard = self.root / "apps/apple/KoeKit/Sources/Guard.swift"
        mark = self.root.parent / "pid"
        # Waits only when the code is broken; then it writes its number.
        text = "if grep -q 'n >= 0' apps/apple/KoeKit/Sources/Guard.swift; then echo $$ > '%s.new'; mv '%s.new' '%s'; exec sleep 50; fi" % (mark, mark, mark)
        spec = self.root.parent / "controls.json"
        spec.write_text(json.dumps([self.item(package=None, command=text, must_fail=True)]))
        for number in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            with self.subTest(number):
                mark.unlink(missing_ok=True)
                tool = subprocess.Popen([sys.executable, "-B", r.__file__, "run", str(spec), "--worktree", str(self.root),
                                         "--out", str(self.root.parent / ("out%d" % number))], stdout=subprocess.DEVNULL, preexec_fn=plain_signals)
                self.addCleanup(lambda tool=tool: tool.poll() is None and tool.kill())
                ends = time.monotonic() + 20
                while not mark.exists():
                    self.assertLess(time.monotonic(), ends, "the control did not start")
                    time.sleep(0.02)
                self.assertNotEqual(guard.read_text(), GUARD)
                tool.send_signal(number)
                self.assertEqual(tool.wait(20), 128 + number)
                self.assertEqual(guard.read_text(), GUARD)
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(mark.read_text()), 0)

    def test_every_passing_python_test_is_seen(self):
        log = ("test_a (x.T.test_a) ... ok\ntest_b (x.T.test_b)\nWhat it does. ... ok\n"
               "test_c (x.T.test_c) ... printed\nok\ntest_d (x.T.test_d) ... skipped 'no'\ntest_e (x.T.test_e) ... ok\n")
        self.assertEqual(r.observe(log, False)["passed"], {"test_a", "test_b", "test_c", "test_e"})

    def test_edit_is_undone_when_the_run_breaks_off(self):
        queue = [0]

        def run(argv, cwd, log, timeout):
            if not queue:
                raise KeyboardInterrupt
            Path(log).write_text(self.PASSED)
            return queue.pop()
        with self.assertRaises(KeyboardInterrupt):
            r.execute(r.load([self.item()], self.root)[0], self.root, self.out, run=run, report=lambda *_: None)
        self.assertEqual((self.root / "apps/apple/KoeKit/Sources/Guard.swift").read_text(), GUARD)

    def test_signal_just_before_the_file_is_restored_does_not_leave_it_broken(self):
        held, ended = r.held_signals, []

        def late():
            if ended.pop() if ended else False:
                raise SystemExit(143)  # What the handler does when TERM arrives right here.
            return held()

        def run(argv, cwd, log, timeout):
            Path(log).write_text(self.PASSED)
            if "n >= 0" in (self.root / "apps/apple/KoeKit/Sources/Guard.swift").read_text():
                ended.append(True)
            return 0
        with mock.patch.object(r, "held_signals", late), self.assertRaises(SystemExit):
            r.execute(r.load([self.item()], self.root)[0], self.root, self.out, run=run, report=lambda *_: None)
        self.assertEqual((self.root / "apps/apple/KoeKit/Sources/Guard.swift").read_text(), GUARD)

    def test_signal_after_a_failed_restore_does_not_hide_it(self):
        held, calls = r.held_signals, []

        @contextlib.contextmanager
        def cut_short():
            calls.append(1)
            with held() as received:
                yield received
            if len(calls) == 1:
                raise SystemExit(143)  # TERM arrives as soon as it is no longer held.

        def run(argv, cwd, log, timeout):
            Path(log).write_text(self.PASSED)
            return 0
        with mock.patch.object(r, "held_signals", cut_short), mock.patch.object(r, "put_back", return_value=["Guard.swift: full"]):
            with self.assertRaises((r.NotRestored, SystemExit)) as caught:
                r.execute(r.load([self.item()], self.root)[0], self.root, self.out, run=run, report=lambda *_: None)
        self.assertIsInstance(caught.exception, r.NotRestored)
        rows = json.loads((self.out / "result.json").read_text())["controls"]
        self.assertEqual([row["status"] for row in rows], ["NOT_RESTORED"])

    def test_every_file_is_restored_even_when_one_cannot_be(self):
        first, second = self.root / "first", self.root / "second"
        second.write_text("broken")
        failed = r.put_back({first / "absent": b"whole", second: b"whole"})
        self.assertEqual((len(failed), second.read_text()), (1, "whole"))
        self.assertIn("absent", failed[0])

    def test_only_a_clean_detached_worktree_is_changed(self):
        r.require_disposable(self.root)
        self.write("apps/apple/KoeKit/Sources/Guard.swift", GUARD + "// work\n")
        with self.assertRaises(ValueError):
            r.require_disposable(self.root)
        subprocess.run(["git", "-C", str(self.root), "checkout", "-q", "--", "."], check=True)
        subprocess.run(["git", "-C", str(self.root), "checkout", "-q", "-b", "work"], check=True)
        with self.assertRaises(ValueError):
            r.require_disposable(self.root)

    def test_real_process_past_its_limit_is_reported(self):
        log = self.root.parent / "log"
        self.assertIsNone(r.invoke(["sleep", "30"], self.root, log, 0.05))

    def test_process_left_by_a_failing_control_is_stopped_or_reported(self):
        """The child is the test's own; its number is written down so that it can be ended here."""
        log, mark = self.root.parent / "log", self.root.parent / "child"
        code = ("import pathlib, subprocess, sys, time\n"
                "child = subprocess.Popen(['sleep', '50'], start_new_session=%r)\n"
                "pathlib.Path(%r).write_text(str(child.pid)); time.sleep(1.5); sys.exit(1)")

        def gone():
            try:
                os.kill(int(mark.read_text()), 0)
            except ProcessLookupError:
                return True
            return False
        self.addCleanup(lambda: gone() or os.kill(int(mark.read_text()), signal.SIGKILL))
        with mock.patch.object(r, "SETTLE", 0.3), mock.patch.object(r, "GRACE", 0.5):
            self.assertEqual(r.invoke([sys.executable, "-c", code % (False, str(mark))], self.root, log, 30), 1)
            self.assertTrue(gone(), "the next control would run beside it")
            with mock.patch.object(r, "print", create=True), self.assertRaises(r.ProcessesLeft) as caught:
                r.invoke([sys.executable, "-c", code % (True, str(mark))], self.root, log, 30)
        self.assertIn(mark.read_text(), str(caught.exception))
        self.assertFalse(gone(), "a process outside the command's group was signalled")


if __name__ == "__main__":
    unittest.main()
