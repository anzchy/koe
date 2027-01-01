#!/usr/bin/env python3
"""Give one idle herdr agent one brief at a time and wait, within limits, until it is done.

  audit      a queue of review briefs for one auditor
  implement  one brief for an implementer in its own worktree

Before each brief the session is cleared, and only when it is idle with an empty input box.
Within a queue the previous report must also have ended. For the first brief this tool knows
no earlier report: whoever starts it checks first that the previous one is complete.
Dialogs are never answered. Every stop prints a code, the reason and the screen.
Formal runs still register and send with dispatch.py; this tool keeps no run records."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

from dispatch import json_result

END = "AUDIT_REPORT_END"
DIALOG = re.compile(r"esc close|Keyboard:|Do you want|Allow |Yes, |Permissions —|esc to")
NOTICE = re.compile(r"You['’]ve reached your [^.]{1,60}?quota limit\.(?: Resets [^.]{1,40}\.)?")
POLL = 10
STILL = 6  # Looks without a change, one minute, before an agent that is not working counts as stopped.


class Stop(Exception):
    def __init__(self, code, detail=""):
        super().__init__(code + (" " + detail if detail else ""))
        self.code = code


# Screen text. These functions take text and nothing else, so each case can be tested.

def tail(text, lines):
    return text.rstrip().splitlines()[-lines:]


def quota_box(text):
    """The selection box is open now. The notice line alone never means that."""
    return any(re.fullmatch(r"\W*Quota limit reached\W*", line) for line in tail(text, 15))


def quota_notices(text):
    return NOTICE.findall(" ".join(text.split()))


def new_quota_notice(before, now):
    """A notice stays on screen after it stops being true, so only a new one counts."""
    old, current = quota_notices(before), quota_notices(now)
    return len(current) > len(old) or bool(set(current) - set(old))


def input_ready(text):
    lines = tail(text, 12)
    return (any(re.fullmatch(r"\s*[>❯]\s*", line) for line in lines)
            and not DIALOG.search("\n".join(lines)) and not quota_box(text))


def same_screen(before, now):
    """Numbers are left out: a clock or a countdown is not progress."""
    return before is not None and re.sub(r"\d+", "", before) == re.sub(r"\d+", "", now)


def work_goes_on(text):
    """Claude can end a turn while its own background command runs; it continues by itself."""
    ends = [line for line in text.splitlines() if line.lstrip().startswith("✻ ")]
    return bool(ends) and re.search(r"\d+ shells? still running", ends[-1]) is not None and input_ready(text)


def marker_line(text, marker):
    return any(re.fullmatch(r"\W*" + re.escape(marker) + r"\W*", line) for line in text.splitlines())


def report_text_ended(text):
    lines = text.strip().splitlines()
    return bool(lines) and lines[-1] == END


def report_ended(path):
    try:
        return report_text_ended(Path(path).read_text(encoding="utf-8"))
    except (OSError, UnicodeError):
        return False


def invoke(argv):
    return subprocess.run(argv, text=True, capture_output=True, timeout=30, check=False)


class Session:
    def __init__(self, pane, name="koe", run=invoke, clock=time.monotonic, sleep=time.sleep):
        self.pane, self.run, self.clock, self.sleep = pane, run, clock, sleep
        self.command = ["herdr", "--session", name]
        self.terminal = None

    def read(self, args, parse):
        for attempt in range(3):
            if attempt:
                self.sleep(5)
            try:
                return parse(self.run(self.command + args))
            except (OSError, ValueError, subprocess.SubprocessError):
                continue
        raise Stop("HERDR_UNAVAILABLE", " ".join(args[:2]))

    def agent(self):
        rows = self.read(["agent", "list"], lambda done: json_result(done)["result"]["agents"])
        found = [row for row in rows if row.get("pane_id") == self.pane]
        if len(found) != 1:
            raise Stop("AGENT_MISSING", self.pane)
        terminal = found[0].get("terminal_id")
        if self.terminal not in (None, terminal):
            raise Stop("AGENT_CHANGED", "another terminal is in this pane")
        self.terminal = terminal
        return found[0]

    def status(self):
        return self.agent().get("agent_status")

    def screen(self, lines=40):
        def text(done):
            if done.returncode:
                raise ValueError
            return done.stdout
        return self.read(["pane", "read", self.pane, "--lines", str(lines)], text)

    def prompt(self, text):
        """Never repeated: a failed call may still have reached the agent."""
        try:
            done = self.run(self.command + ["agent", "prompt", self.pane, text])
        except (OSError, subprocess.SubprocessError):
            done = None
        if done is None or done.returncode:
            raise Stop("SEND_NOT_CONFIRMED", "look at the pane before sending again")

    def ready(self):
        if self.status() not in ("idle", "done"):
            return False
        text = self.screen()
        return input_ready(text) and not work_goes_on(text)

    def stop(self, code, detail=""):
        raise Stop(code, detail + "\n" + self.screen())

    def wait_ready(self, limit, code):
        started = self.clock()
        while not self.ready():
            if quota_box(self.screen()):
                self.stop("QUOTA_USED_UP", "the quota box is open; nothing was chosen")
            if self.clock() - started >= limit:
                self.stop(code, "waited %ds" % limit)
            self.sleep(POLL)

    def clear(self, leftovers, ready_limit):
        self.wait_ready(ready_limit, "NOT_READY")
        self.prompt("/new" if self.agent().get("agent") == "codex" else "/clear")
        self.sleep(6)
        self.wait_ready(30, "NOT_CLEARED")
        if re.search(leftovers, self.screen(200)):
            self.stop("NOT_CLEARED", "text of the previous task is still there")

    def turn(self, brief, finished, limit):
        """Send one brief and return when finished() is true and the agent has stopped, also in the background."""
        before = self.screen()
        self.prompt("请完整阅读 %s 并按其执行。" % brief)
        started, seen_working, previous, still = self.clock(), False, None, 0
        while True:
            status, text, spent = self.status(), self.screen(), self.clock() - started
            working = status == "working"
            still = still + 1 if not working and same_screen(previous, text) else 0
            # A box on an unchanged screen is waiting for the user, whatever the status says.
            if quota_box(text) and (not working or text == previous):
                self.stop("QUOTA_USED_UP", brief.name + ": the quota box is open; nothing was chosen")
            if status == "blocked":
                self.stop("NEEDS_USER", brief.name)
            if not working:
                background, written = work_goes_on(text), finished()
                if written and input_ready(text) and not background:
                    return
                if new_quota_notice(before, text):
                    self.stop("QUOTA_USED_UP", brief.name)
                if not seen_working and not written and spent >= 60:
                    self.stop("NOT_STARTED", brief.name + ": do not send again before looking")
                # An unknown dialog has no empty input box, so its text must not be needed here.
                if not background and (spent > 120 and input_ready(text) or still >= STILL):
                    reason = "" if input_ready(text) else ": there is no empty input box; something may be waiting for an answer"
                    if written:
                        reason += "; the result is written"
                    if quota_notices(text):
                        reason += ": a quota notice from before this task is on screen; it does not prove the cause"
                    self.stop("STOPPED_WITHOUT_END", brief.name + reason)
            if spent >= limit:
                self.stop("TIME_LIMIT", "%s: %ds" % (brief.name, limit))
            seen_working, previous = seen_working or working, text
            self.sleep(POLL)


def say(text):
    print(time.strftime("%H:%M:%S"), text, flush=True)


def brief_problems(brief, marker, output):
    problems = []
    try:
        if marker not in brief.read_text(encoding="utf-8"):
            problems.append("%s does not name %s" % (brief, marker))
    except (OSError, UnicodeError):
        problems.append("cannot read %s" % brief)
    if output.exists():
        problems.append("%s already exists" % output)
    return problems


def audit(session, items, limit=5400, ready_limit=600, report=say):
    problems = [p for brief, output in items for p in brief_problems(brief, END, output)]
    if len({output for _, output in items}) != len(items):
        problems.append("two briefs share one report")
    if problems:
        raise Stop("BAD_INPUT", "\n".join(problems))
    for brief, output in items:
        session.clear(r"AUDIT_\w+_COMPLETE|VERDICT:", ready_limit)
        session.turn(brief, lambda: report_ended(output), limit)
        report("%s %s" % (output.name, output.read_text(encoding="utf-8").splitlines()[0]))


def implement(session, worktree, brief, handoff, marker, limit=10800, ready_limit=60, report=say):
    problems = brief_problems(brief, marker, handoff)
    if not worktree.is_dir():
        problems.append("no worktree %s" % worktree)
    if problems:
        raise Stop("BAD_INPUT", "\n".join(problems))

    def moved():
        row = session.agent()
        return any(row.get(key) and Path(row[key]).resolve() == worktree for key in ("foreground_cwd", "cwd"))

    session.clear("COMPLETE", ready_limit)
    if not moved():
        session.prompt("/cd %s" % worktree)
        session.sleep(6)
        session.wait_ready(30, "NOT_READY")
        # herdr may still show the start directory; then the agent's own answer counts.
        answer = "Movedto%s" % worktree
        if not moved() and answer not in "".join(session.screen().split()):
            session.stop("WRONG_DIRECTORY", str(worktree))
    session.turn(brief, lambda: handoff.is_file() and marker_line(session.screen(120), marker)
                 and input_ready(session.screen()), limit)
    report("FINISHED %s" % handoff.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    queue = commands.add_parser("audit", help="send review briefs one after another")
    queue.add_argument("items", nargs="+", metavar="BRIEF=REPORT")
    queue.add_argument("--limit", type=int, default=5400, help="seconds for one review")
    single = commands.add_parser("implement", help="send one implementation brief")
    for name in ("worktree", "brief", "handoff"):
        single.add_argument("--" + name, type=Path, required=True)
    single.add_argument("--marker", required=True)
    single.add_argument("--limit", type=int, default=10800, help="seconds for the task")
    for command in (queue, single):
        command.add_argument("--pane", required=True)
        command.add_argument("--session", default=os.environ.get("KOE_HERDR_SESSION", "koe"))
    args = parser.parse_args()
    session = Session(args.pane, args.session)
    try:
        if args.command == "audit":
            pairs = [item.partition("=") for item in args.items]
            if any(not left or not right for left, _, right in pairs):
                raise Stop("BAD_INPUT", "write each item as BRIEF=REPORT")
            audit(session, [(Path(a).resolve(), Path(b).resolve()) for a, _, b in pairs], args.limit)
        else:
            implement(session, args.worktree.resolve(), args.brief.resolve(), args.handoff.resolve(), args.marker, args.limit)
    except Stop as error:
        print(error, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
