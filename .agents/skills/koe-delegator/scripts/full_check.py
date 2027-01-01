#!/usr/bin/env python3
"""Run heavy checks one at a time on this machine.

  run     check.py in a checkout, optionally compared with an earlier run
  exec    any other command under the same lock, for example red_controls.py
  status  show who holds the lock
  clear   remove the lock of a process that no longer exists

A second run queues and shows the holder. If the holder is gone the run stops and says so:
its build may have left work behind, so a person decides.

When a run is interrupted, the command gets TERM and time to undo its changes. When the command
fails, for example because a test reached its limit, what it left behind gets time to end, then
its process group is stopped. Either way the lock is given back only after everything it started
has ended and red_controls.py has restored its files; otherwise it stays, with the reason. After exit code 0 nothing is looked for."""
import argparse
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid
import xml.etree.ElementTree as ET

from dispatch import atomic
from processes import Family, catch_stop_signals, held_signals, interrupted, ps, settle, stop_command, watch

LOCK = "~/.koe/delegator/full-check.lock"
GRACE = 60  # Longer than red_controls.py gives the tests it runs.
SETTLE = 30  # For helpers of Xcode that outlive a failed command for a moment.
LEFT_GRACE = 10  # Between TERM and KILL for what a failed command left in its group.


class LockStop(Exception):
    def __init__(self, code, detail):
        super().__init__(code + " " + detail)
        self.code = code


def process_born(pid):
    """Start time, so that a reused process number is not taken for the holder."""
    return " ".join(ps("-o", "lstart=", "-p", str(pid)).stdout.split())


def process_alive(pid, born):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return process_born(pid) == born


def group_alive(group):
    try:
        os.killpg(group, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        pass
    return True


class Lock:
    def __init__(self, path, owner, clock=time.time, sleep=time.sleep, alive=process_alive, report=print):
        self.path, self.owner, self.token = Path(path), owner, uuid.uuid4().hex
        self.clock, self.sleep, self.alive, self.report = clock, sleep, alive, report

    @contextlib.contextmanager
    def guard(self):
        """Held only while the record is read or changed, never while a check runs."""
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with open(str(self.path) + ".guard", "a") as stream:
            fcntl.flock(stream, fcntl.LOCK_EX)
            yield

    def holder(self):
        try:
            value = json.loads(self.path.read_text(encoding="utf-8"))
            if (type(value["pid"]) is not int or type(value["at"]) not in (int, float)
                    or not all(isinstance(value[key], str) for key in ("owner", "token", "born"))):
                raise ValueError
            return value
        except FileNotFoundError:
            return None
        except (OSError, ValueError, TypeError, KeyError):
            raise LockStop("LOCK_UNREADABLE", "%s; look at it before removing it" % self.path) from None

    def describe(self, holder):
        return "%s, process %d, for %ds" % (holder["owner"], holder["pid"], self.clock() - holder["at"])

    def acquire(self, limit):
        started, shown = self.clock(), None
        while True:
            with self.guard():
                holder = self.holder()
                if holder is None:
                    atomic(self.path, dict(owner=self.owner, token=self.token, pid=os.getpid(),
                                           born=process_born(os.getpid()), at=self.clock(), child=None))
                    return
            if not self.alive(holder["pid"], holder["born"]):
                with self.guard():
                    current = self.holder()
                if current is None or current["token"] != holder["token"]:
                    continue  # It ended normally between the two looks.
                child = holder.get("child")
                left = "; its command still runs as process group %d" % child if child and group_alive(child) else ""
                left += "; " + holder["note"] if isinstance(holder.get("note"), str) else ""
                raise LockStop("LOCK_HOLDER_GONE", "%s no longer exists%s. Nothing was changed. After checking, run: clear --token %s"
                               % (self.describe(holder), left, holder["token"]))
            waited = self.clock() - started
            if waited >= limit:
                raise LockStop("LOCK_TIME_LIMIT", "waited %ds for %s" % (waited, self.describe(holder)))
            if shown is None or self.clock() - shown >= 60:
                self.report("queued behind %s; waited %ds of %ds" % (self.describe(holder), waited, limit))
                shown = self.clock()
            self.sleep(min(5, limit - waited))

    def set_child(self, group):
        with self.guard():
            holder = self.holder()
            if holder is None or holder["token"] != self.token:
                raise LockStop("LOCK_LOST", "the lock was changed while it was held")
            atomic(self.path, dict(holder, child=group))

    def keep(self, note):
        """Leave the lock to a person, with the reason."""
        with self.guard():
            holder = self.holder()
            if holder is not None and holder["token"] == self.token:
                atomic(self.path, dict(holder, note=note))
        self.report("LOCK_KEPT %s. After checking, run: clear --token %s" % (note, self.token))

    def release(self):
        with self.guard():
            holder = self.holder()
            if holder is not None and holder["token"] == self.token:
                self.path.unlink()

    def clear(self, token):
        with self.guard():
            holder = self.holder()
            if holder is None:
                raise LockStop("LOCK_FREE", "there is nothing to clear")
            if holder["token"] != token:
                raise LockStop("LOCK_OTHER_HOLDER", self.describe(holder))
            if self.alive(holder["pid"], holder["born"]):
                raise LockStop("LOCK_HELD", self.describe(holder) + " is still running")
            self.path.unlink()


def run_locked(lock, limit, argv, cwd, env=None):
    lock.acquire(limit)
    process = code = family = None
    try:
        with held_signals() as received:
            process = subprocess.Popen(argv, cwd=cwd, env=env, start_new_session=True)
            family = Family(process.pid)
            lock.set_child(process.pid)
        if received:
            interrupted(received[0])
        code = watch(process, family)
        return code
    finally:
        # Ctrl-C and TERM arrive here; the command must not outlive the lock.
        with held_signals() as received:
            left = ""
            if process is not None and code is None:
                left = stop_command(process, GRACE, family)
            elif process is not None and code:
                settle(family, SETTLE, received)
                left = stop_command(process, LEFT_GRACE, family)
            if left:
                lock.keep(left)
            else:
                lock.release()
        if received and code is not None:
            interrupted(received[0])


def executed_tests(evidence):
    """Names from the xUnit files check.py writes, per check, without argument labels."""
    found = set()
    for path in sorted(Path(evidence).glob("*-xunit/*.xml")):
        for case in ET.parse(path).getroot().iter("testcase"):
            name = re.sub(r"\(.*$", "", case.get("name", ""))
            found.add("%s: %s/%s" % (path.parent.name[:-len("-xunit")], case.get("classname", ""), name))
    return found


def lost_tests(baseline, evidence):
    before = executed_tests(baseline)
    if not before:
        raise ValueError("no executed tests in the baseline %s" % baseline)
    return sorted(before - executed_tests(evidence))


def outcome(output):
    """What the result file of this run says. check.py also ends with 0 for a plan or a query, and then writes none."""
    try:
        value = json.loads(output.read_text(encoding="utf-8"))
        return "PASS" if value["status"] == "passed" and value["checks"] else "FAIL"
    except (OSError, ValueError, TypeError, KeyError):
        return "NOT_RUN"


def check(args, lock):
    repo = args.repo.resolve()
    name = args.name or time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name):
        raise ValueError("bad --name")
    folder = repo / ".koe-evidence/checks"
    evidence, output = folder / name, folder / (name + ".json")
    if evidence.exists() or output.exists():
        raise ValueError("%s already exists" % evidence)
    if args.baseline and not executed_tests(args.baseline):
        raise ValueError("no executed tests in the baseline %s" % args.baseline)
    argv = [sys.executable, "-B", str(repo / ".agents/skills/koe-delegator/scripts/check.py"), "--repo", str(repo),
            "--profile", args.profile, "--evidence-root", str(evidence), "--output", str(output), *args.options]
    code = run_locked(lock, args.wait, argv, repo)
    lost = lost_tests(args.baseline, evidence) if args.baseline else []
    for test in lost:
        print("LOST_TEST " + test)
    result = outcome(output)
    if result == "PASS" and (code or lost):
        result = "FAIL"
    print("FULL_CHECK %s %s" % (result, output))
    return 0 if result == "PASS" else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--lock", type=Path, default=Path(os.environ.get("KOE_CHECK_LOCK", LOCK)))
    parser.add_argument("--wait", type=int, default=7200, help="longest time in the queue, in seconds")
    parser.add_argument("--owner", help="shown to others in the queue; default is the directory name")
    commands = parser.add_subparsers(dest="command", required=True)
    full = commands.add_parser("run", help="options after -- go to check.py")
    full.add_argument("--repo", type=Path, default=Path.cwd())
    full.add_argument("--profile", choices=("skills", "apple", "auto"), default="auto")
    full.add_argument("--name", help="evidence directory under .koe-evidence/checks; must be new")
    full.add_argument("--baseline", type=Path, help="evidence directory of an earlier run; none of its tests may disappear")
    full.add_argument("options", nargs="*")
    other = commands.add_parser("exec")
    other.add_argument("argv", nargs="+")
    commands.add_parser("status")
    commands.add_parser("clear").add_argument("--token", required=True)
    args = parser.parse_args()
    catch_stop_signals()
    place = args.repo.resolve() if args.command == "run" else Path.cwd()
    lock = Lock(args.lock.expanduser(), args.owner or place.name,
                report=lambda text: print(time.strftime("%H:%M:%S"), text, flush=True))
    try:
        if args.command == "run":
            return check(args, lock)
        if args.command == "exec":
            return run_locked(lock, args.wait, args.argv, Path.cwd())
        if args.command == "clear":
            lock.clear(args.token)
            print("cleared")
            return 0
        holder = lock.holder()
        print("free" if holder is None else lock.describe(holder) + (
            "" if lock.alive(holder["pid"], holder["born"]) else "; this process no longer exists, token " + holder["token"]))
        return 0
    except (LockStop, OSError, ValueError, ET.ParseError) as error:
        print(error, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
