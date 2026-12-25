#!/usr/bin/env python3
"""Durable private task/event/action ledger. Events are not acceptance verdicts."""
import argparse
import contextlib
import copy
import fcntl
import json
import hashlib
import math
import os
from pathlib import Path
import re
import tempfile
import time

ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
READ_ONLY = {"verify", "schedule", "inspect", "preflight"}
EXTERNAL = {"dispatch", "open_pr", "merge", "close_issue", "comment", "push", "ack", "audit"}

TASK_STATUSES = frozenset({"pending", "ready", "dispatched", "working", "inflight", "paused", "blocked", "done", "completed", "failed", "cancelled", "superseded"})
PRESEND_REASONS = frozenset({"preflight_failed", "listener_or_presend_check_failed"})

class StateError(ValueError): pass

def definition_digest(definition):
    return hashlib.sha256(json.dumps(definition, sort_keys=True, separators=(",", ":"), ensure_ascii=False, allow_nan=False).encode()).hexdigest()

def task_status(value):
    if not isinstance(value, str) or value not in TASK_STATUSES:
        raise StateError("unknown task status")
    return value

def ident(value):
    if not isinstance(value, str) or not ID.fullmatch(value): raise StateError("invalid identifier")
    return value

def clone(value):
    try: return json.loads(json.dumps(value, allow_nan=False))
    except (ValueError, TypeError): raise StateError("finite JSON required") from None

class RunStore:
    def __init__(self, root):
        self.root = Path(root).resolve()
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.root, 0o700)
        self.file = self.root / "run.json"
    @contextlib.contextmanager
    def _lock(self):
        if self.file.is_symlink(): raise StateError("unsafe state path")
        fd = os.open(self.root / "run.lock", os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0), 0o600)
        with os.fdopen(fd, "a+") as stream:
            os.fchmod(stream.fileno(), 0o600)
            fcntl.flock(stream, fcntl.LOCK_EX)
            yield
    def _read(self):
        if not self.file.exists(): raise StateError("run not initialized")
        result = json.loads(self.file.read_text())
        if result.get("schema") != 1: raise StateError("invalid state")
        return result
    def _write(self, value):
        value["revision"] += 1
        fd, name = tempfile.mkstemp(prefix=".run-", dir=self.root)
        try:
            with os.fdopen(fd, "w") as out:
                os.fchmod(out.fileno(), 0o600)
                json.dump(value, out, ensure_ascii=False, allow_nan=False, indent=2)
                out.write("\n"); out.flush(); os.fsync(out.fileno())
            os.replace(name, self.file)
            fd = os.open(self.root, os.O_RDONLY)
            try: os.fsync(fd)
            finally: os.close(fd)
        finally:
            if os.path.exists(name): os.unlink(name)
    def initialize(self, run_id, scope, authorization):
        ident(run_id); scope = clone(scope); authorization = clone(authorization)
        if not isinstance(scope, dict) or not isinstance(authorization, dict): raise StateError("objects required")
        if not {"repo", "spec", "issues", "integration_branch", "default_branch"} <= scope.keys(): raise StateError("scope fields missing")
        if (not isinstance(scope["repo"], str) or not scope["repo"] or type(scope["spec"]) is not int or scope["spec"] < 1
            or not isinstance(scope["issues"], list) or not scope["issues"] or any(type(n) is not int or n < 1 for n in scope["issues"])
            or len(set(scope["issues"])) != len(scope["issues"]) or not isinstance(scope["integration_branch"], str)
            or not isinstance(scope["default_branch"], str) or not scope["integration_branch"] or not scope["default_branch"]
            or scope["integration_branch"] == scope["default_branch"]): raise StateError("invalid scope")
        if any(type(v) is not bool for v in authorization.values()) or authorization.get("merge_default", False): raise StateError("invalid authorization")
        with self._lock():
            if self.file.exists():
                old = self._read()
                if (old["run_id"], old["scope"], old["authorization"]) != (run_id, scope, authorization): raise StateError("run identity reused")
                return copy.deepcopy(old)
            run = dict(schema=1, run_id=run_id, scope=scope, authorization=authorization, tasks={}, events={}, actions={}, revision=0)
            self._write(run); return copy.deepcopy(run)
    def load(self):
        with self._lock(): return copy.deepcopy(self._read())
    def register_task(self, task_id, metadata):
        ident(task_id); metadata = clone(metadata)
        if not isinstance(metadata, dict): raise StateError("task metadata object required")
        # New registrations always have canonical status. Legacy state is not
        # silently normalized by load(); schedulers must block unknown values.
        metadata.setdefault("status", "pending")
        task_status(metadata["status"])
        with self._lock():
            run = self._read()
            if task_id in run["tasks"]:
                if run["tasks"][task_id] != metadata: raise StateError("task identity reused")
                return copy.deepcopy(metadata)
            if metadata.get("issue") is not None and metadata["issue"] not in run["scope"]["issues"]: raise StateError("task outside scope")
            run["tasks"][task_id] = metadata; self._write(run); return copy.deepcopy(metadata)
    def update_task(self, task_id, changes, expected_revision=None):
        """CAS-update mutable fields. Task lifecycle is status; phase is not canonical."""
        ident(task_id); changes = clone(changes)
        allowed = {"status", "pr", "reports", "required_checks", "required_ci", "required_criteria", "dispatch"}
        if not isinstance(changes, dict) or not changes or set(changes) - allowed:
            raise StateError("only explicit mutable task fields may change")
        if expected_revision is not None and type(expected_revision) is not int:
            raise StateError("invalid expected revision")
        if "status" in changes:
            task_status(changes["status"])
            # Only supersede_blocked can establish the evidence that releases a
            # previous round. A public status edit must never hide sent work.
            if changes["status"] == "superseded":
                raise StateError("use controlled supersede_blocked, not a status edit")
        if "pr" in changes and (type(changes["pr"]) is not int or changes["pr"] < 1):
            raise StateError("invalid pull request")
        if "required_ci" in changes:
            required_ci = changes["required_ci"]
            if (not isinstance(required_ci, list) or not required_ci
                    or not all(isinstance(name, str) and name.strip() for name in required_ci)
                    or len(set(required_ci)) != len(required_ci)):
                raise StateError("required_ci must be a nonempty unique string list")
        for key in ("reports", "required_checks"):
            if key in changes and not isinstance(changes[key], list): raise StateError("list task field required")
        for key in ("required_criteria", "dispatch"):
            if key in changes and not isinstance(changes[key], dict): raise StateError("object task field required")
        with self._lock():
            run = self._read()
            if expected_revision is not None and run["revision"] != expected_revision:
                raise StateError("revision conflict")
            task = run["tasks"].get(task_id)
            if task is None: raise StateError("unknown task")
            if "dispatch" in changes and changes["dispatch"] != task.get("dispatch"):
                in_flight = any(a["task_id"] == task_id and a["kind"] in {"dispatch", "audit"}
                                and a["status"] in {"running", "completed", "uncertain"}
                                for a in run["actions"].values())
                if in_flight or task.get("status") in {"dispatched", "working", "inflight", "done", "completed", "superseded"}:
                    raise StateError("dispatch identity already in flight")
                fixed = dict(task.get("source", {}))
                fixed.update({key: task[key] for key in ("base", "head", "attempt", "issue") if key in task})
                fixed["task_id"] = task_id
                new = changes["dispatch"]
                if any(key in new and new[key] != value for key, value in fixed.items()):
                    raise StateError("dispatch cannot override task identity")
                if "source" in new and new["source"] != task.get("source"):
                    raise StateError("dispatch source mismatch")
            if all(task.get(k) == v for k, v in changes.items()): return copy.deepcopy(task)
            task.update(changes); self._write(run); return copy.deepcopy(task)
    @staticmethod
    def _action(value, run):
        value = clone(value)
        if not isinstance(value, dict): raise StateError("action object required")
        ident(value.get("id")); ident(value.get("task_id"))
        if value["task_id"] not in run["tasks"] or value.get("kind") not in READ_ONLY | EXTERNAL: raise StateError("unknown task or action kind")
        if set(value) - {"id", "task_id", "kind", "payload", "depends_on"}: raise StateError("runner fields are reserved")
        value.setdefault("payload", {}); value.setdefault("depends_on", [])
        if not isinstance(value["payload"], dict) or not isinstance(value["depends_on"], list): raise StateError("invalid action shape")
        for dep in value["depends_on"]: ident(dep)
        if value["id"] in value["depends_on"] or len(set(value["depends_on"])) != len(value["depends_on"]): raise StateError("invalid dependency")
        return value
    def accept_event(self, event, next_actions):
        event, next_actions = clone(event), clone(next_actions)
        if not isinstance(event, dict) or not isinstance(next_actions, list) or not next_actions: raise StateError("invalid event shape")
        event_id = ident(event.get("id", event.get("event_id")))
        if "id" in event and "event_id" in event and event["id"] != event["event_id"]: raise StateError("ambiguous event id")
        event = dict(event, id=event_id); event.pop("event_id", None); ident(event.get("task_id"))
        with self._lock():
            run = self._read()
            if event["task_id"] not in run["tasks"]: raise StateError("event task unknown")
            meta = run["tasks"][event["task_id"]]
            for k in ("attempt", "source", "base", "head"):
                if k in meta and event.get(k) != meta[k]: raise StateError("event identity mismatch")
            actions = [self._action(a, run) for a in next_actions]
            # The event belongs to its producer. Next actions can target other
            # registered tasks in this run, such as independent audit children.
            if len({a["id"] for a in actions}) != len(actions): raise StateError("invalid event action set")
            graph = {k: a["depends_on"] for k, a in run["actions"].items()}
            for a in actions:
                if a["id"] in run["actions"] and run["actions"][a["id"]]["definition"] != a: raise StateError("action id reused")
                graph[a["id"]] = a["depends_on"]
            def visit(node, stack, done):
                if node not in graph: raise StateError("unknown dependency")
                if node in stack: raise StateError("dependency cycle")
                if node in done: return
                for dep in graph[node]: visit(dep, stack | {node}, done)
                done.add(node)
            done = set()
            for node in graph: visit(node, set(), done)
            identity = dict(event=event, actions=actions)
            if event_id in run["events"]:
                if run["events"][event_id]["identity"] != identity: raise StateError("event id reused")
                return dict(event_id=event_id, ack_ready=True, duplicate=True)
            for action in actions:
                if action["id"] not in run["actions"]:
                    run["actions"][action["id"]] = dict(action, definition=copy.deepcopy(action), status="pending", owner=None, lease_until=None, result=None)
            run["events"][event_id] = dict(identity=identity, accepted_at=time.time(), ack_ready=True)
            self._write(run)
            return dict(event_id=event_id, ack_ready=True, duplicate=False)
    def pending_actions(self):
        run = self.load()
        return [a for a in run["actions"].values() if a["status"] == "pending" and all(run["actions"][d]["status"] == "completed" for d in a["depends_on"])]
    def claim(self, action_id, owner, lease_seconds=300):
        ident(action_id); ident(owner)
        if type(lease_seconds) not in (int, float) or not math.isfinite(lease_seconds) or lease_seconds <= 0: raise StateError("invalid lease")
        with self._lock():
            run = self._read(); a = run["actions"].get(action_id)
            if not a or a["status"] != "pending": raise StateError("action not pending")
            if any(run["actions"][d]["status"] != "completed" for d in a["depends_on"]): raise StateError("dependency not completed")
            previous = a.setdefault("lease_owners", [])
            if owner in previous: raise StateError("recovered action needs a new execution owner")
            previous.append(owner)
            number = a.get("attempt_number", 0) + 1
            permission = a.get("replay_authorization")
            digest = definition_digest(a["definition"])
            if permission is not None and (permission.get("action_id") != action_id
                or permission.get("definition_sha256") != digest
                or permission.get("from_attempt") != number - 1
                or permission.get("for_attempt") != number):
                raise StateError("replay authorization does not bind this attempt")
            a.setdefault("history", []).append(dict(event="claim", at=time.time(), attempt_number=number,
                previous_status=a["status"], previous_result=copy.deepcopy(a.get("result"))))
            a.pop("replay_authorization", None)
            a.update(status="running", owner=owner, lease_until=time.time() + lease_seconds,
                attempt_number=number, claimed_at=time.time(), definition_sha256=digest,
                attempt_authorization=copy.deepcopy(permission), result=None)
            self._write(run); return copy.deepcopy(a)
    def _finish(self, action_id, owner, status, result):
        ident(action_id); ident(owner); result = clone(result)
        with self._lock():
            run = self._read(); a = run["actions"].get(action_id)
            if a and a["status"] == status and a["owner"] == owner and a["result"] == result:
                return copy.deepcopy(a)
            if not a or a["status"] != "running" or a["owner"] != owner: raise StateError("action not owned")
            if a["lease_until"] <= time.time(): raise StateError("expired lease needs reconciliation")
            a.update(status=status, result=result, lease_until=None); self._write(run); return copy.deepcopy(a)
    def complete(self, action_id, owner, result): return self._finish(action_id, owner, "completed", result)
    def block(self, action_id, owner, reason): return self._finish(action_id, owner, "blocked", dict(reason=str(reason)))
    def recover(self):
        with self._lock():
            run = self._read(); changed = []
            for a in run["actions"].values():
                if a["status"] == "running" and a["lease_until"] <= time.time():
                    a.update(status="uncertain" if a["kind"] in EXTERNAL else "pending", owner=None, lease_until=None); changed.append(a["id"])
            if changed: self._write(run)
            return changed
    @staticmethod
    def _readback(action, outcome, result, allow_runtime=False):
        result = clone(result)
        evidence = result.get("evidence") if isinstance(result, dict) else None
        if outcome not in {"applied", "not_applied", "blocked"} or not isinstance(evidence, dict):
            raise StateError("read-back evidence required")
        sources = {"dispatch": {"herdr", "codex"}, "audit": {"herdr", "codex"}, "push": {"git"},
                   "ack": {"codex"}}.get(action["kind"], {"gh"})
        if allow_runtime:
            sources = sources | {"runtime"}
        if (evidence.get("action_id") != action["id"] or evidence.get("kind") != action["kind"]
            or evidence.get("outcome") != outcome or evidence.get("source") not in sources
            or type(evidence.get("observed_at")) not in (int, float)
            or not math.isfinite(evidence["observed_at"]) or evidence["observed_at"] <= 0
            or evidence["observed_at"] < action.get("claimed_at", 0)
            or type(evidence.get("attempt_number")) is not int
            or evidence["attempt_number"] != action.get("attempt_number", 0)
            or evidence.get("definition_sha256") != definition_digest(action["definition"])):
            raise StateError("read-back does not bind the current action attempt")
        return result

    @staticmethod
    def _authorize_replay(action, result):
        action["replay_authorization"] = dict(action_id=action["id"],
            definition_sha256=definition_digest(action["definition"]),
            from_attempt=action.get("attempt_number", 0), for_attempt=action.get("attempt_number", 0) + 1,
            evidence=copy.deepcopy(result["evidence"]))

    def _blocked_safe(self, action, result):
        if action["kind"] in READ_ONLY:
            return self._readback(action, "not_applied", result, allow_runtime=True)
        if action["kind"] in {"dispatch", "audit"}:
            if (action.get("result") or {}).get("reason") not in PRESEND_REASONS:
                raise StateError("delivered or unknown dispatch cannot be reset")
            journal = self.root / ("dispatch-" + action["id"] + ".json")
            if journal.exists():
                data = json.loads(journal.read_text())
                if data.get("phase") not in {"preflight", "registered", "reconciled_not_applied"}:
                    raise StateError("dispatch journal may contain a sent prompt")
            # Local proof is sufficient only after both owned pre-send reason and
            # journal barriers above show that no prompt was sent. Uncertain
            # effects still use reconcile(), where runtime proof is forbidden.
            return self._readback(action, "not_applied", result, allow_runtime=True)
        return self._readback(action, "not_applied", result)

    def resume_blocked(self, action_id, result, expected_revision=None):
        ident(action_id)
        with self._lock():
            run = self._read()
            if expected_revision is not None and (type(expected_revision) is not int or run["revision"] != expected_revision):
                raise StateError("revision conflict")
            action = run["actions"].get(action_id)
            if not action or action["status"] != "blocked": raise StateError("action is not blocked")
            proof = self._blocked_safe(action, result)
            action.setdefault("history", []).append(dict(event="resume_blocked", at=time.time(),
                attempt_number=action.get("attempt_number", 0), result=copy.deepcopy(action.get("result")), evidence=proof))
            if action["kind"] in EXTERNAL: self._authorize_replay(action, proof)
            action.update(status="pending", owner=None, lease_until=None, result=proof)
            self._write(run); return copy.deepcopy(action)

    def supersede_blocked(self, action_id, replacement_task_id, result, expected_revision=None):
        ident(action_id); ident(replacement_task_id)
        with self._lock():
            run = self._read()
            if expected_revision is not None and (type(expected_revision) is not int or run["revision"] != expected_revision):
                raise StateError("revision conflict")
            action = run["actions"].get(action_id)
            if not action or action["status"] != "blocked": raise StateError("action is not blocked")
            replacement = run["tasks"].get(replacement_task_id)
            original = run["tasks"][action["task_id"]]
            if (not replacement or replacement_task_id == action["task_id"]
                or replacement.get("issue") != original.get("issue")
                or replacement.get("issue") not in run["scope"]["issues"]
                or replacement.get("status") not in {"pending", "ready"}):
                raise StateError("replacement task is not a new scoped round")
            proof = self._blocked_safe(action, result)
            action.setdefault("history", []).append(dict(event="supersede_blocked", at=time.time(),
                attempt_number=action.get("attempt_number", 0), result=copy.deepcopy(action.get("result")), evidence=proof))
            action.update(status="superseded", superseded_by=replacement_task_id, owner=None, lease_until=None)
            if not any(a["task_id"] == action["task_id"] and a["status"] in {"pending", "running", "blocked", "uncertain"}
                       for a in run["actions"].values()):
                original["status"] = "superseded"
            self._write(run); return copy.deepcopy(action)

    def reconcile(self, action_id, outcome, result):
        ident(action_id)
        with self._lock():
            run = self._read(); action = run["actions"].get(action_id)
            if not action or action["status"] != "uncertain": raise StateError("action is not uncertain")
            proof = self._readback(action, outcome, result)
            action.setdefault("history", []).append(dict(event="reconcile", at=time.time(),
                attempt_number=action.get("attempt_number", 0), outcome=outcome, evidence=proof))
            if outcome == "not_applied": self._authorize_replay(action, proof)
            action.update(status={"applied": "completed", "not_applied": "pending", "blocked": "blocked"}[outcome], result=proof)
            self._write(run); return copy.deepcopy(action)


def main():
    p = argparse.ArgumentParser(description=__doc__); p.add_argument("--store", type=Path, required=True)
    p.add_argument("command", choices=["init", "status", "register", "update", "event", "pending", "claim", "complete", "block", "recover", "reconcile", "resume-blocked", "supersede-blocked"])
    p.add_argument("--input", type=Path); p.add_argument("--action"); p.add_argument("--owner"); p.add_argument("--lease", type=float, default=300); p.add_argument("--outcome"); p.add_argument("--replacement-task"); p.add_argument("--revision", type=int)
    args = p.parse_args(); store = RunStore(args.store); data = json.loads(args.input.read_text()) if args.input else {}
    if args.command == "init": result = store.initialize(data["run_id"], data["scope"], data["authorization"])
    elif args.command == "status": result = store.load()
    elif args.command == "register": result = store.register_task(data["task_id"], data["metadata"])
    elif args.command == "update": result = store.update_task(data["task_id"], data["changes"], data.get("expected_revision"))
    elif args.command == "event": result = store.accept_event(data["event"], data["next_actions"])
    elif args.command == "pending": result = store.pending_actions()
    elif args.command == "claim": result = store.claim(args.action, args.owner, args.lease)
    elif args.command == "complete": result = store.complete(args.action, args.owner, data)
    elif args.command == "block": result = store.block(args.action, args.owner, data["reason"])
    elif args.command == "recover": result = store.recover()
    elif args.command == "resume-blocked": result = store.resume_blocked(args.action, data, args.revision)
    elif args.command == "supersede-blocked": result = store.supersede_blocked(args.action, args.replacement_task, data, args.revision)
    else: result = store.reconcile(args.action, args.outcome, data)
    print(json.dumps(result, ensure_ascii=False, indent=2))

if __name__ == "__main__":
    try: main()
    except (OSError, ValueError, KeyError, TypeError) as error: raise SystemExit("runtime failed: " + type(error).__name__)
