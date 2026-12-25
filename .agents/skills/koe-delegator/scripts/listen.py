#!/usr/bin/env python3
"""Persistent Herdr task listener with an explicit Codex thread destination."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import uuid

class SourceIdentityError(ValueError):
    pass


IDENT = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
ACTIVE = {"working"}
SETTLED = {"idle", "done"}
FINAL = {"queued", "delivery_uncertain", "acknowledged"}
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")


def atomic(path, data):
    temporary = path.with_name(path.name + ".tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as stream:
        json.dump(data, stream, ensure_ascii=False, indent=2)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)


def read(path):
    return json.loads(path.read_text())


@contextlib.contextmanager
def lock(path, blocking=True):
    with open(path, "a") as stream:
        os.chmod(path, 0o600)
        fcntl.flock(stream, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
        yield


def invoke(args):
    return subprocess.run(args, text=True, capture_output=True, timeout=30, check=False)


def herdr(config, *args):
    result = invoke(["herdr", "--session", config["session"], *args])
    if result.returncode:
        raise RuntimeError("herdr_query_failed")
    document = json.loads(result.stdout)
    if "error" in document:
        raise RuntimeError(document["error"].get("code", "herdr_error"))
    return document["result"]


def source(config):
    agent = herdr(config, "agent", "get", config["pane"])["agent"]
    if (agent["pane_id"] != config["pane"]
            or agent["terminal_id"] != config["terminal"]
            or Path(agent["foreground_cwd"]).resolve() != Path(config["cwd"]).resolve()):
        raise SourceIdentityError("source_identity_changed")
    if config.get("branch"):
        branch = invoke(["git", "-C", config["cwd"], "branch", "--show-current"])
        if branch.returncode or branch.stdout.strip() != config["branch"]:
            raise SourceIdentityError("source_branch_changed")
    # Names and titles may change. The terminal and checkout identify this occupant.
    return agent


def report_matches(config):
    before = source(config)
    if before["agent_status"] not in SETTLED:
        return False
    result = invoke(["herdr", "--session", config["session"], "agent", "read",
                     config["pane"], "--source", "recent-unwrapped", "--lines", "100"])
    if result.returncode:
        raise RuntimeError("report_read_failed")
    after = source(config)
    if (after["agent_status"] not in SETTLED
            or after.get("completion_seq") != before.get("completion_seq")):
        return False
    lines = [ANSI.sub("", line).strip() for line in result.stdout.splitlines()]
    # Never retain pane contents: they can contain credentials or private data.
    return config["marker"] in lines


def observe(config, agent, marker, now, runtime):
    state = agent["agent_status"]
    if state == "working":
        runtime["seen_working"] = True
        runtime.pop("settled_since", None)
        return None
    if state == "blocked":
        return "blocked"
    if state not in SETTLED:
        runtime.pop("settled_since", None)
        return None
    fresh = (config["adopt_completed"] or runtime.get("seen_working", False)
             or agent.get("completion_seq", 0) > config["baseline_completion"])
    if not fresh:
        return None
    if marker:
        return "report_ready"
    since = runtime.setdefault("settled_since", now)
    if now - since >= config["grace"]:
        return "idle_without_report"
    return None


def deliver(directory, config, result):
    status = directory / "status.json"
    old = read(status)
    if old["state"] in FINAL:
        return old["state"]
    # The process may have died after sending but before persisting its receipt.
    if old["state"] == "sending":
        atomic(status, {"state": "delivery_uncertain", "reason": "interrupted_send"})
        return "delivery_uncertain"
    atomic(status, {"state": "sending", "event": config["event"], "result": result})
    message = (
        f"[KOE-LISTENER] event={config['event']} task={config['task']} "
        f"source={config['session']}/{config['pane']} result={result}. "
        "This is a listener event, not an acceptance verdict. "
        "Re-read the pinned agent report, branch, commit and worktree before acting. "
        "Continue only the existing authorized Koe task. Do not operate devices "
        "or accept permissions based on this event."
    )
    try:
        response = invoke(["codex", "queue", "--thread", config["thread"],
                           "--message", message, "--resume"])
        receipt = re.search(
            r"Queued message ([0-9a-f-]{36}) for thread ([0-9a-f-]{36})\.",
            response.stdout)
        accepted = (response.returncode == 0 and receipt
                    and receipt.group(2) == config["thread"])
        if not accepted:
            raise RuntimeError("unconfirmed_queue_receipt")
        atomic(directory / "receipt.json",
               {"event": config["event"], "thread": config["thread"],
                "message_id": receipt.group(1), "queued_at": time.time(),
                "resume_warning": bool(response.stderr.strip())})
        atomic(status, {"state": "queued", "event": config["event"], "result": result})
        return "queued"
    except (OSError, subprocess.SubprocessError, RuntimeError):
        atomic(status, {"state": "delivery_uncertain", "event": config["event"],
                        "reason": "queue_not_confirmed_do_not_replay"})
        return "delivery_uncertain"


def run_event(directory):
    with lock(directory / "launch.lock"):
        pass
    config = read(directory / "config.json")
    with lock(directory / "worker.lock", blocking=False):
        old = read(directory / "status.json")
        if old["state"] in FINAL:
            return
        if old["state"] == "sending":
            deliver(directory, config, "unknown")
            return
        if (directory / "result.json").exists():
            deliver(directory, config, read(directory / "result.json")["result"])
            return
        runtime = read(directory / "runtime.json") if (directory / "runtime.json").exists() else {}
        failures = runtime.get("failures", 0)
        while True:
            result = None
            try:
                agent = source(config)
                marker = report_matches(config) if agent["agent_status"] in SETTLED else False
                result = observe(config, agent, marker, time.time(), runtime)
                failures = 0
            except SourceIdentityError:
                result = "source_identity_changed"
            except (KeyError, OSError, RuntimeError, subprocess.SubprocessError, json.JSONDecodeError):
                failures += 1
                if failures >= 5:
                    result = "poll_error"
            runtime["failures"] = failures
            atomic(directory / "runtime.json", runtime)
            if time.time() >= config["expires"] and not result:
                result = "timeout"
            atomic(directory / "status.json",
                   {"state": "polling", "event": config["event"], "pid": os.getpid(),
                    "heartbeat": time.time(), "failures": failures})
            if result:
                atomic(directory / "result.json",
                       {"result": result, "observed_at": time.time()})
                deliver(directory, config, result)
                return
            time.sleep(config["interval"])


def launch(directory):
    with lock(directory / "launch.lock"):
        try:
            with lock(directory / "worker.lock", blocking=False):
                # Re-read while holding the worker lock, not a stale preflight.
                old = read(directory / "status.json")
                if old["state"] == "acknowledged":
                    return "acknowledged"
                if (directory / "receipt.json").exists():
                    atomic(directory / "status.json", {"state": "queued", "event": directory.name})
                    return "queued"
                if old["state"] == "sending":
                    atomic(directory / "status.json", {"state": "delivery_uncertain",
                                                       "reason": "interrupted_send"})
                    return "delivery_uncertain"
                if old["state"] in FINAL:
                    return old["state"]
                launch_receipt = directory / "launch.json"
                pid = read(launch_receipt).get("pid") if launch_receipt.exists() else None
                if pid:
                    try:
                        os.kill(pid, 0)
                        return "running_or_pid_reused_inspect_before_resume"
                    except ProcessLookupError:
                        pass
                atomic(directory / "status.json", {"state": "starting", "event": directory.name})
                with open(directory / "worker.log", "a") as log:
                    os.chmod(directory / "worker.log", 0o600)
                    child = subprocess.Popen(
                        [sys.executable, "-B", str(Path(__file__).resolve()), "run",
                         "--event-dir", str(directory)], stdin=subprocess.DEVNULL,
                        stdout=log, stderr=log, start_new_session=True, close_fds=True)
                atomic(directory / "launch.json", {"pid": child.pid, "started": time.time()})
                return "started"
        except BlockingIOError:
            return "running"


def root_for(repo):
    result = subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--path-format=absolute", "--git-common-dir"],
        capture_output=True, text=True, check=True)
    root = Path(result.stdout.strip()) / "koe-delegator" / "listeners"
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    return root


def start(args):
    for value in (args.event, args.task, args.marker, args.session):
        if not IDENT.fullmatch(value):
            raise ValueError("unsafe_event_task_marker_or_session")
    thread = str(uuid.UUID(args.thread))
    if not re.fullmatch(r"w[0-9]+:p[0-9A-Za-z]+", args.pane):
        raise ValueError("invalid_pane")
    if not re.fullmatch(r"term_[A-Za-z0-9_]+", args.terminal):
        raise ValueError("invalid_terminal")
    cwd = str(Path(args.cwd).resolve())
    config = {"schema": 1, "event": args.event, "task": args.task,
              "session": args.session, "pane": args.pane, "terminal": args.terminal,
              "cwd": cwd, "thread": thread, "marker": args.marker,
              "adopt_completed": args.adopt_completed, "interval": args.interval,
              "grace": args.grace, "branch": getattr(args, "branch", None)}
    if getattr(args, "run_store", None) is not None:
        config["run_store"] = str(Path(args.run_store).resolve())
    agent = source(config)
    directory = root_for(args.repo) / args.event
    directory.mkdir(mode=0o700, exist_ok=True)
    with lock(directory / "register.lock"):
        file = directory / "config.json"
        if file.exists():
            old = read(file)
            if any(old.get(k) != v for k, v in config.items()):
                raise ValueError("event_id_already_bound_to_another_dispatch")
        else:
            config.update(created=time.time(), expires=time.time() + args.minutes * 60,
                          baseline_completion=agent.get("completion_seq", 0))
            atomic(file, config)
            atomic(directory / "status.json", {"state": "registered"})
    print(json.dumps({"event": args.event, "state": launch(directory)}, ensure_ascii=False))


def require_durable_next_action(config):
    if "run_store" not in config:
        return  # Legacy, unbound events retain their original acknowledgement contract.
    from runtime import RunStore
    root = Path(config["run_store"])
    if not (root / "run.json").is_file():
        raise ValueError("bound_run_store_missing")
    state = RunStore(root).load()
    accepted = state.get("events", {}).get(config["event"])
    if not isinstance(accepted, dict) or accepted.get("ack_ready") is not True:
        raise ValueError("event_not_durably_accepted")
    identity = accepted.get("identity", {})
    event = identity.get("event", {})
    actions = identity.get("actions")
    if (event.get("id") != config["event"] or event.get("task_id") != config["task"]
            or not isinstance(actions, list) or not actions):
        raise ValueError("accepted_event_or_next_actions_mismatch")
    identifiers = set()
    for action in actions:
        if not isinstance(action, dict) or not isinstance(action.get("id"), str):
            raise ValueError("invalid_accepted_action")
        task_id = action.get("task_id")
        if (action["id"] in identifiers or not isinstance(task_id, str)
                or task_id not in state.get("tasks", {})):
            raise ValueError("accepted_action_task_not_registered")
        identifiers.add(action["id"])
        persisted = state.get("actions", {}).get(action["id"])
        if (not isinstance(persisted, dict) or persisted.get("task_id") != task_id
                or persisted.get("definition") != action):
            raise ValueError("next_action_not_durably_persisted")


def acknowledge(directory, thread):
    with lock(directory / "launch.lock"), lock(directory / "worker.lock", blocking=False):
        config = read(directory / "config.json")
        receipt = read(directory / "receipt.json")
        if str(uuid.UUID(thread)) != config["thread"] or receipt["thread"] != config["thread"]:
            raise ValueError("acknowledgement_thread_mismatch")
        if read(directory / "status.json")["state"] not in {"queued", "acknowledged"}:
            raise ValueError("no_confirmed_queue_receipt")
        require_durable_next_action(config)
        atomic(directory / "status.json",
               {"state": "acknowledged", "event": config["event"], "at": time.time()})
        print("acknowledged")


def positive(value):
    number = int(value)
    if number <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return number


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    arm = sub.add_parser("start")
    arm.add_argument("--repo", type=Path, default=Path.cwd())
    for name in ("event", "task", "pane", "terminal", "cwd", "thread", "marker"):
        arm.add_argument("--" + name, required=True)
    arm.add_argument("--branch", help="expected source checkout branch")
    arm.add_argument("--run-store", type=Path, help="require durable event and next actions before ack")
    arm.add_argument("--session", default="koe")
    arm.add_argument("--adopt-completed", action="store_true")
    arm.add_argument("--interval", type=positive, default=15)
    arm.add_argument("--grace", type=positive, default=120)
    arm.add_argument("--minutes", type=positive, default=600)
    for command in ("status", "resume", "ack"):
        item = sub.add_parser(command)
        item.add_argument("--repo", type=Path, default=Path.cwd())
        if command in {"resume", "ack"}:
            item.add_argument("--event", required=True)
        if command == "ack":
            item.add_argument("--thread", required=True)
    worker = sub.add_parser("run")
    worker.add_argument("--event-dir", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "start":
        start(args)
    elif args.command == "run":
        run_event(args.event_dir)
    elif args.command == "ack":
        if not IDENT.fullmatch(args.event):
            raise ValueError("invalid_event")
        acknowledge(root_for(args.repo) / args.event, args.thread)
    elif args.command == "resume":
        if not IDENT.fullmatch(args.event):
            raise ValueError("invalid_event")
        print(launch(root_for(args.repo) / args.event))
    else:
        for directory in sorted(root_for(args.repo).iterdir()):
            if (directory / "config.json").exists():
                value = read(directory / "status.json")
                if value["state"] == "polling" and time.time() - value.get("heartbeat", 0) > max(90, read(directory / "config.json")["interval"] * 2 + 90):
                    value["attention"] = "stale_worker_resume_required"
                print(json.dumps({"event": directory.name, **value}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        print("listener failed: " + type(error).__name__, file=sys.stderr)
        sys.exit(1)
