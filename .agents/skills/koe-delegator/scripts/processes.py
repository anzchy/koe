#!/usr/bin/env python3
"""Stop a command that this process started, and say what is still running afterwards.

Used by full_check.py and red_controls.py. Only the command's own process group is ever
signalled. Other descendants are recognised by number and start time, and only reported."""
import contextlib
import os
import signal
import subprocess
import time

STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
NOT_RESTORED = 90  # Exit code of red_controls.py: a file it broke is still broken. Unusual, so that no other command means it.
LOOK_EVERY = 1  # Seconds between two looks at the descendants of a running command.
PS_ERRORS = (OSError, ValueError, subprocess.SubprocessError)


def interrupted(number, _frame=None):
    raise SystemExit(128 + number)


def catch_stop_signals():
    """Closing the terminal, Ctrl-C and TERM all end in the same cleanup. nohup stays in force."""
    for number in STOP_SIGNALS:
        if signal.getsignal(number) != signal.SIG_IGN:
            signal.signal(number, interrupted)


@contextlib.contextmanager
def held_signals():
    """Keep a start or a cleanup whole. Yields the signals that arrived meanwhile."""
    received = []
    before = {number: signal.getsignal(number) for number in STOP_SIGNALS}
    for number, handler in before.items():
        if handler != signal.SIG_IGN:
            signal.signal(number, lambda got, _frame: received.append(got))
    try:
        yield received
    finally:
        for number, handler in before.items():
            signal.signal(number, handler)


def ps(*options):
    """A start time is compared as text, so the language and the time zone must not change it."""
    return subprocess.run(["ps", *options], text=True, capture_output=True, timeout=10, check=False,
                          env=dict(os.environ, LC_ALL="C", TZ="UTC"))


def processes():
    """Every running process: number -> (parent, group, start time). Ended ones are left out."""
    done = ps("-axo", "pid=,ppid=,pgid=,stat=,lstart=")
    if done.returncode or not done.stdout.strip():
        raise OSError("ps failed")
    rows = (line.split(None, 4) for line in done.stdout.splitlines())
    return {int(row[0]): (int(row[1]), int(row[2]), " ".join(row[4].split())) for row in rows if not row[3].startswith("Z")}


class Family:
    """The command, its process group and its descendants, also those in other groups."""

    def __init__(self, leader):
        self.leader, self.known, self.in_group = leader, {}, True

    def running(self):
        table = processes()
        alive = {pid for pid, born in self.known.items() if pid in table and table[pid][2] == born}
        # Once empty, the group is over; its number may come back for someone else.
        group = {pid for pid, row in table.items() if row[1] == self.leader} if self.in_group else set()
        alive |= group
        self.in_group = bool(group)
        while True:
            more = {pid for pid, row in table.items() if row[0] in alive} - alive
            if not more:
                break
            alive |= more
        self.known.update({pid: table[pid][2] for pid in alive})
        return sorted(alive)


def watch(process, family, limit=None):
    """Wait for the command and note its descendants meanwhile: once a parent has ended, a child
    in another group can no longer be traced. Raises TimeoutExpired after `limit` seconds."""
    ends = None if limit is None else time.monotonic() + limit
    while True:
        with contextlib.suppress(*PS_ERRORS):
            family.running()
        try:
            return process.wait(LOOK_EVERY if ends is None else max(0, min(LOOK_EVERY, ends - time.monotonic())))
        except subprocess.TimeoutExpired:
            if ends is not None and time.monotonic() >= ends:
                raise


def settle(family, limit, received=()):
    """Give what an ended command left behind time to end by itself. A stop signal ends the wait."""
    ends = time.monotonic() + limit
    while time.monotonic() < ends and not received:
        with contextlib.suppress(*PS_ERRORS):
            if not family.running():
                return
        time.sleep(0.1)


def signal_group(group, number):
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(group, number)


def stop_command(process, grace, family):
    """TERM first, so that the command can undo its own changes; KILL after `grace` seconds.

    `process` must lead its own group; `family` is what was noted about it. Returns "" when
    everything ended and the command did its own cleanup, otherwise what a person has to look at."""
    left = None
    with contextlib.suppress(*PS_ERRORS):
        left = family.running()  # Before TERM: later the parents are gone and the tree is lost.
    if family.in_group:
        signal_group(process.pid, signal.SIGTERM)
    ends = time.monotonic() + grace
    while True:
        ended = process.poll() is not None
        with contextlib.suppress(*PS_ERRORS):
            left = family.running()
            if ended and not left:
                break
        if time.monotonic() >= ends:
            break
        time.sleep(0.1)
    killed = process.poll() is None or process.returncode == -signal.SIGKILL
    if process.poll() is None or left is None or left:
        if family.in_group:  # An empty group's number may already belong to someone else.
            signal_group(process.pid, signal.SIGKILL)
        process.wait()
        time.sleep(0.2)
        try:
            left = family.running()
        except PS_ERRORS:
            left = None
    notes = []
    if killed:
        notes.append("the command was killed and could not undo its changes")
    if process.returncode == NOT_RESTORED:
        notes.append("the command could not restore the files it had changed")
    if left is None:
        notes.append("the running processes could not be listed")
    elif left:
        notes.append("still running: process " + ", ".join(map(str, left)))
    return "; ".join(notes)
