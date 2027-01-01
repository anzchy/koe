#!/usr/bin/env python3
"""Break the code on purpose, one control at a time, and confirm that the named tests fail.

  check  validate the whole file and list every problem; runs and changes nothing
  run    the same check, then the unbroken baseline, then each control

The file is a list, or {"controls": [...]}. One control:
  id                 letters, digits, dot, dash, underscore
  file, old, new     repository path; old must occur once, or exactly `count` times
  edits              instead of the three above: a list of {file, old, new, count}
  package, filter    swift test in KoeKit, KoeApp, KoeProbe or KoeCLI; filter defaults to must_fail
  command            instead of package: any shell command, run in the worktree
  must_fail          test function names; true only for a command that has no named tests
  note               free text

`run` changes files, so it accepts only a clean worktree with a detached HEAD.
A test run that reaches its limit is stopped, and so is what a failed one leaves behind. If
something of it still runs after that, the file is restored and the whole run ends with
PROCESSES_LEFT: later results could not be trusted.
Exit: 0 all red, 1 some control is not red, 2 bad file or worktree, 3 baseline failed,
4 processes left, 90 a file could not be restored; full_check.py then keeps its lock."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time

from processes import NOT_RESTORED, Family, catch_stop_signals, held_signals, interrupted, settle, stop_command, watch

APPS = "apps/apple"
FIELDS = {"id", "file", "old", "new", "count", "edits", "package", "filter", "command", "must_fail", "note"}
GRACE = 10
SETTLE = 30  # For helpers that outlive a failed test run for a moment.
STRICT = ["-Xswiftc", "-swift-version", "-Xswiftc", "6", "-Xswiftc", "-strict-concurrency=complete"]


class ProcessesLeft(Exception):
    """A test run ended or was stopped, but not everything it started has ended."""


class NotRestored(Exception):
    """A file that a control broke is still broken."""


def git(root, *args):
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout


class Sources:
    """Which tests and packages the checkout really has."""

    def __init__(self, root):
        self.root = Path(root).resolve()
        self.packages = {path.parent.name: path.read_text(encoding="utf-8")
                         for path in sorted((self.root / APPS).glob("*/Package.swift"))}
        self.swift = {}
        self.python = {}
        for name in git(self.root, "ls-files", "-co", "--exclude-standard", "--", "*.py", "*.swift").splitlines():
            path = self.root / name
            if not path.is_file():
                continue
            parts = Path(name).parts
            text = path.read_text(encoding="utf-8", errors="replace")
            if path.suffix == ".py":
                for test in re.findall(r"^\s*(?:async\s+)?def (test\w*)\(", text, re.M):
                    self.python.setdefault(test, set()).add(name)
            elif len(parts) > 4 and "/".join(parts[:2]) == APPS and parts[3] == "Tests":
                for mark in re.finditer(r"@Test\b", text):
                    function = re.compile(r"\bfunc\s+(\w+)").search(text, mark.end())
                    if function:
                        self.swift.setdefault(function[1], set()).add(parts[2])

    def built_by(self, package):
        """The package and the local packages it depends on."""
        found, queue = set(), [package]
        while queue:
            name = queue.pop()
            if name in self.packages and name not in found:
                found.add(name)
                queue += re.findall(r'\.package\(\s*(?:name:\s*"[^"]*",\s*)?path:\s*"\.\./(\w+)"', self.packages[name])
        return found

    def python_files(self, command):
        """Test files a unittest command runs, or None when that cannot be read from it."""
        try:
            words = shlex.split(command)
        except ValueError:
            return None
        if any(word in ("&&", "||", "|", ";") or word.endswith(";") for word in words) or "unittest" not in words:
            return None
        rest = words[words.index("unittest") + 1:]
        if rest[:1] == ["discover"]:
            start, pattern = ".", "test*.py"
            for index, word in enumerate(rest[:-1]):
                if word in ("-s", "--start-directory"):
                    start = rest[index + 1]
                elif word in ("-p", "--pattern"):
                    pattern = rest[index + 1]
            folder = (self.root / start).resolve()
            if self.root != folder and self.root not in folder.parents:
                return None
            return {path.relative_to(self.root).as_posix() for path in folder.rglob(pattern)}
        files = set()
        for word in rest:
            if word.startswith("-"):
                continue
            path = word if word.endswith(".py") else None
            parts = word.split(".")
            while path is None and parts:
                if (self.root / ("/".join(parts) + ".py")).is_file():
                    path = "/".join(parts) + ".py"
                parts.pop()
            if path is None:
                return None
            files.add(path)
        return files or None


def edit_problems(item, root):
    edits = item.get("edits")
    if edits is None:
        edits = [{key: item[key] for key in ("file", "old", "new", "count") if key in item}]
    elif not isinstance(edits, list) or not edits or not all(isinstance(edit, dict) for edit in edits):
        return [], ["edits must be a list of objects"]
    elif any(key in item for key in ("file", "old", "new", "count")):
        return [], ["use edits or file/old/new, not both"]
    problems, texts = [], {}
    for number, edit in enumerate(edits, 1):
        place = "edit %d: " % number if len(edits) > 1 else ""
        missing = [key for key in ("file", "old", "new") if not isinstance(edit.get(key), str) or key != "new" and not edit[key]]
        problems += [place + "missing " + key for key in missing]
        problems += [place + "unknown field " + key for key in sorted(set(edit) - {"file", "old", "new", "count"})]
        count = edit.get("count", 1)
        if type(count) is not int or count < 1:
            problems.append(place + "count must be a positive number")
            continue
        if missing:
            continue
        path = root / edit["file"]
        if Path(edit["file"]).is_absolute() or ".." in Path(edit["file"]).parts or root not in path.resolve().parents:
            problems.append(place + "file must be inside the repository")
            continue
        if path not in texts:
            try:
                texts[path] = path.read_bytes().decode("utf-8")
            except (OSError, UnicodeError):
                problems.append(place + "cannot read " + edit["file"])
                continue
        found = texts[path].count(edit["old"])
        if found != count:
            problems.append(place + "old found %d times in %s, expected %d" % (found, edit["file"], count))
        elif edit["old"] == edit["new"]:
            problems.append(place + "changes nothing")
        else:
            texts[path] = texts[path].replace(edit["old"], edit["new"])
    return [dict(edit, count=edit.get("count", 1)) for edit in edits], problems


def test_problems(names, package, command, files, sources):
    """Every named test must exist where the control is going to run."""
    problems = []
    if package is not None and package not in sources.packages:
        return ["no package " + package]
    if package is not None:
        built = sources.built_by(package)
        for name in files:
            parts = Path(name).parts
            if len(parts) > 2 and "/".join(parts[:2]) == APPS and parts[2] in sources.packages and parts[2] not in built:
                problems.append("%s does not build %s" % (package, name))
    selected = sources.python_files(command) if command and package is None else None
    for name in names:
        swift, python = sources.swift.get(name, set()), sources.python.get(name, set())
        if not swift and not python:
            problems.append("no test named " + name)
        elif package is not None and package not in swift:
            problems.append("test %s is in %s, not in %s" % (name, ", ".join(sorted(swift or python)), package))
        elif selected is not None and not python & selected:
            problems.append("%s is in %s, which the command does not run" % (name, ", ".join(sorted(python or swift))))
    return problems


def load(items, root, package=None):
    """Return the controls and every problem in all of them. Nothing is run or changed."""
    root = Path(root).resolve()
    if isinstance(items, dict):
        items = items.get("controls")
    if not isinstance(items, list) or not items:
        return [], ["the file lists no controls"]
    sources, controls, problems, seen = Sources(root), [], [], set()
    for number, item in enumerate(items, 1):
        if not isinstance(item, dict):
            problems.append("control %d is not an object" % number)
            continue
        name = item.get("id")
        found = []
        if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,80}", name) or re.fullmatch(r"baseline\d+", name):
            found.append("bad or missing id %r" % (name,))
            name = "control %d" % number
        elif name in seen:
            found.append("id is used twice")
        seen.add(name)
        found += ["unknown field " + key for key in sorted(set(item) - FIELDS)]
        edits, wrong = edit_problems(item, root)
        found += wrong
        command, chosen, names = item.get("command"), item.get("package"), item.get("must_fail")
        if command is not None and (not isinstance(command, str) or not command.strip()):
            found.append("command must be text")
            command = None
        elif command is not None and (chosen is not None or "filter" in item):
            found.append("use package or command, not both")
        elif command is None:
            chosen = chosen or package
            if not isinstance(chosen, str):
                found.append("needs package or command")
                chosen = None
        if names is not True and (not isinstance(names, list) or not names
                                  or not all(isinstance(test, str) and re.fullmatch(r"\w+", test) for test in names)):
            found.append("must_fail must list test function names")
            names = []
        elif names is True and command is None:
            found.append("must_fail must list test function names when a package is tested")
        if chosen is not None:
            chosen = chosen.removeprefix(APPS + "/").rstrip("/")
        elif command and re.search(r"\bswift\s+test\b", command):
            path = re.search(r"--package-path[= ]+['\"]?(?:\./)?%s/(\w+)" % APPS, command)
            if path:
                chosen = path[1]
            else:
                found.append("swift test needs --package-path %s/NAME" % APPS)
        files = [edit["file"] for edit in edits if isinstance(edit.get("file"), str)]
        found += test_problems(names if isinstance(names, list) else [], chosen, command, files, sources)
        problems += ["%s: %s" % (name, text) for text in found]
        pattern = item.get("filter") or "|".join(names if isinstance(names, list) else [])
        controls.append(dict(id=name, edits=edits, must_fail=names, package=chosen, command=command, filter=pattern))
    return controls, problems


def arguments(package, command, pattern):
    if command:
        return ["bash", "-c", command]
    return ["swift", "test", "--package-path", "%s/%s" % (APPS, package), "--disable-automatic-resolution",
            *STRICT, "--filter", pattern]


def invoke(argv, cwd, log, timeout):
    """Return the exit code, or None when the limit was reached and everything was stopped.

    Raises ProcessesLeft when something still runs after the limit or after a failure."""
    left = ""
    with open(log, "wb") as stream:
        process = code = family = None
        try:
            with held_signals() as received:
                process = subprocess.Popen(argv, cwd=cwd, stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
                family = Family(process.pid)
            if received:
                interrupted(received[0])
            code = watch(process, family, timeout)
        except subprocess.TimeoutExpired:
            pass
        finally:
            if process is not None and code != 0:
                with held_signals() as received:
                    if code is not None:
                        settle(family, SETTLE, received)
                    # The tests have nothing to undo here, so only what still runs matters.
                    left = stop_command(process, GRACE, family)
                    left = left if "still running" in left or "listed" in left else ""
                    if left:
                        print("PROCESSES_LEFT " + left, file=sys.stderr, flush=True)
    # Only after the limit or a failure: an interrupted run has left through its exception.
    if received:
        interrupted(received[0])
    if left:
        raise ProcessesLeft(left)
    return code


def observe(log, swift):
    """What the log proves. Tests count by name, not by exit code."""
    failed = set(re.findall(r"✘ Test (\w+)\(.*(?:failed after|recorded an issue)", log))
    failed |= set(re.findall(r"^FAIL: (test\w*) \(", log, re.M))
    raised = set(re.findall(r"^ERROR: (\w+) \((?!unittest\.loader)", log, re.M))  # Also setUpClass and the like.
    passed = set(re.findall(r"Test (\w+)\(.*\).* passed after", log))
    current = None  # unittest -v may put a description or printed text between the name and "ok"
    for line in log.splitlines():
        start = re.match(r"(test\w*) \(", line)
        current = start[1] if start else current
        if current and (line == "ok" or line.endswith("... ok")):
            passed.add(current)
            current = None
    ran = "Test run with" in log
    broken = None
    if "unittest.loader._FailedTest" in log or swift and not ran and "error: " in log:
        broken = "BUILD_ERROR"
    elif swift and not ran:
        broken = "NO_TEST_RUN"
    elif raised or "Traceback" in log and "AssertionError" not in log:
        broken = "RAISED"
    return dict(failed=failed, raised=raised, passed=passed, named=ran or bool(passed), broken=broken)


def ended_by_signal(code):
    """A run that was cut short proves nothing, whatever its log already says."""
    return code is not None and (code < 0 or 128 < code < 160)  # A shell reports the signal of its command as 128 + number.


def not_started(code, log, before):
    """For a control without test names: why a failure proves nothing, or None.

    `before` is the log of the passing baseline. Text that was already there is not a reason."""
    def new(pattern):
        return len(re.findall(pattern, log, re.M)) > len(re.findall(pattern, before, re.M))
    if new(r"^\s*(?:SyntaxError|IndentationError|TabError)\b") or new(r"syntax error near|syntax error:"):
        return "BUILD_ERROR"
    if code in (126, 127) or new(r"can't open file|: No module named "):
        return "NOT_STARTED"
    return None


def baselines(controls):
    """One unbroken run per package or command, covering all of its named tests."""
    groups = {}
    for control in controls:
        key = ("command", control["command"]) if control["command"] else ("package", control["package"])
        groups.setdefault(key, []).append(control)
    for (kind, value), members in groups.items():
        names = sorted({test for member in members if member["must_fail"] is not True for test in member["must_fail"]})
        pattern = "|".join(sorted({member["filter"] for member in members}))
        yield arguments(value, None, pattern) if kind == "package" else arguments(None, value, None), names, members[0]


def put_back(before):
    """Write every file back, also after one of them failed. Returns what could not be restored."""
    failed = []
    for path, data in before.items():
        try:
            path.write_bytes(data)
        except OSError as error:
            failed.append("%s: %s" % (path, error.strerror or error))
    return failed


def is_swift(control):
    return control["command"] is None or bool(re.search(r"\bswift\s+test\b", control["command"]))


def execute(controls, root, out, timeout=1800, run=invoke, report=print):
    root, out = Path(root).resolve(), Path(out)
    out.mkdir(parents=True, mode=0o700)
    untouched = git(root, "status", "--porcelain", "--untracked-files=no")
    result = dict(status="BASELINE_FAILED", head=git(root, "rev-parse", "HEAD").strip(), baseline=[], controls=[])
    passed_logs = {}

    def attempt(name, argv, control):
        started, log = time.monotonic(), out / (name + ".log")
        code = run(argv, root, log, timeout)
        seen = observe(log.read_text(encoding="utf-8", errors="replace"), is_swift(control))
        return code, seen, round(time.monotonic() - started)

    def text(name):
        return (out / (name + ".log")).read_text(encoding="utf-8", errors="replace")

    def save():
        (out / "result.json").write_text(json.dumps(result, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")

    def stop(name, rows, error):
        rows.append(dict(id=name, status="PROCESSES_LEFT", detail=str(error)))
        result["status"] = "PROCESSES_LEFT"
        save()
        report("PROCESSES_LEFT %s: %s. Nothing more was run" % (name, error))
        return result

    def restore(name, before):
        with held_signals() as received:
            failed = put_back(before)
            if not failed:
                before.clear()
            elif result["status"] != "NOT_RESTORED":
                result["controls"].append(dict(id=name, status="NOT_RESTORED", detail="; ".join(failed)))
                result["status"] = "NOT_RESTORED"
                with contextlib.suppress(OSError):  # The disk may be full.
                    save()
        if failed:
            raise NotRestored("; ".join(failed))
        if received:
            interrupted(received[0])

    for number, (argv, names, first) in enumerate(baselines(controls)):
        try:
            code, seen, seconds = attempt("baseline%d" % number, argv, first)
        except ProcessesLeft as error:
            return stop("baseline%d" % number, result["baseline"], error)
        absent = sorted(set(names) - seen["passed"]) if seen["named"] or is_swift(first) else []
        state = "PASS" if code == 0 and not absent and not seen["failed"] and not seen["raised"] else (
            "TIMEOUT" if code is None else "ENDED_BY_SIGNAL" if ended_by_signal(code) else seen["broken"] if code and seen["broken"] else "FAILED" if code else "TESTS_NOT_RUN")
        row = dict(status=state, failed=sorted(seen["failed"] | seen["raised"]), not_run=absent, seconds=seconds)
        result["baseline"].append(row)
        passed_logs[first["command"]] = text("baseline%d" % number)
        report("baseline%d %s failed=%s not_run=%s %ds" % (number, state, row["failed"], absent, seconds))
    save()
    if any(row["status"] != "PASS" for row in result["baseline"]):
        report("BASELINE_FAILED: no control was run")
        return result
    for control in controls:
        before, left = {}, None
        try:
            try:
                for edit in control["edits"]:
                    path = root / edit["file"]
                    before.setdefault(path, path.read_bytes())
                    path.write_bytes(path.read_bytes().replace(edit["old"].encode(), edit["new"].encode()))
                code, seen, seconds = attempt(control["id"], arguments(control["package"], control["command"], control["filter"]), control)
            except ProcessesLeft as error:
                left = error
            finally:
                restore(control["id"], before)
        finally:
            restore(control["id"], before)  # Again, if a signal cut the first call short. Otherwise there is nothing left to do.
        if left is not None:
            return stop(control["id"], result["controls"], left)
        if git(root, "status", "--porcelain", "--untracked-files=no") != untouched:
            raise ValueError("%s: the command changed tracked files" % control["id"])
        names = control["must_fail"]
        missing = [] if names is True else sorted(set(names) - seen["failed"])
        if ended_by_signal(code):
            seen["broken"] = "ENDED_BY_SIGNAL"
        elif names is True and code and not seen["broken"]:
            seen["broken"] = not_started(code, text(control["id"]), passed_logs[control["command"]])
        state = ("TIMEOUT" if code is None else "NOT_RED" if code == 0 else seen["broken"]
                 or ("NOT_RED" if missing else "RED"))
        row = dict(id=control["id"], status=state, failed=sorted(seen["failed"]), raised=sorted(seen["raised"]), missing=missing, seconds=seconds)
        result["controls"].append(row)
        save()
        report("%s %s failed=%s raised=%s missing=%s %ds" % (control["id"], state, row["failed"], row["raised"], missing, seconds))
    result["status"] = "ALL_RED" if all(row["status"] == "RED" for row in result["controls"]) else "NOT_ALL_RED"
    save()
    report(result["status"])
    return result


def require_disposable(root):
    """Controls overwrite files: never do that to someone's branch or unsaved work."""
    if subprocess.run(["git", "-C", str(root), "symbolic-ref", "-q", "HEAD"], capture_output=True, check=False).returncode == 0:
        raise ValueError("%s is on a branch; use a detached worktree" % root)
    if git(root, "status", "--porcelain", "--untracked-files=no"):
        raise ValueError("%s has changes" % root)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("check", "run"))
    parser.add_argument("controls", type=Path)
    parser.add_argument("--worktree", type=Path, default=Path(os.environ.get("KOE_RED_WORKTREE", ".")))
    parser.add_argument("--package", help="for controls that name neither package nor command")
    parser.add_argument("--head", help="run: commit to check out first")
    parser.add_argument("--out", type=Path, help="run: new directory for logs and result.json")
    parser.add_argument("--timeout", type=int, default=1800, help="run: seconds for one test run")
    args = parser.parse_args()
    catch_stop_signals()
    try:
        items = json.loads(args.controls.read_text(encoding="utf-8"))
        root = Path(git(args.worktree, "rev-parse", "--show-toplevel").strip())
        if args.command == "run":
            if args.out is None:
                raise ValueError("run needs --out")
            args.out = args.out.resolve()
            require_disposable(root)
            if args.head:
                git(root, "checkout", "-q", "--detach", args.head)
        controls, problems = load(items, root, args.package)
        if problems:
            raise ValueError("\n".join(problems) + "\n%d problems; nothing was run" % len(problems))
        if args.command == "check":
            print("OK %d controls" % len(controls))
            return 0
        result = execute(controls, root, args.out, args.timeout, report=lambda text: print(text, flush=True))
    except NotRestored as error:
        with held_signals(), contextlib.suppress(OSError):
            print("NOT_RESTORED %s. The code is still broken there" % error, file=sys.stderr, flush=True)
        os._exit(NOT_RESTORED)  # A closed terminal would otherwise turn this into another exit code.
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(error)
        return 2
    return dict(ALL_RED=0, NOT_ALL_RED=1, PROCESSES_LEFT=4).get(result["status"], 3)


if __name__ == "__main__":
    sys.exit(main())
