#!/usr/bin/env python3
"""Plan and reconcile authorized Spec integration actions from fresh evidence."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid

from reports import ReportError, load_artifact, SHA, ID
from runtime import TASK_STATUSES, PRESEND_REASONS

REPO = "anzchy/getseed-app"
KINDS = ("merge_spec", "verify_merge", "record_acceptance", "close_issue", "schedule_successors")
RUNTIME_KIND = dict(merge_spec="merge", verify_merge="verify", record_acceptance="comment", close_issue="close_issue", schedule_successors="schedule")


class AdvanceError(ValueError):
    pass


class UncertainError(AdvanceError):
    pass


def require(value, code):
    if not value:
        raise AdvanceError(code)


def scope_task(state, task_id):
    scope = state["scope"]
    auth = state["authorization"]
    task = dict(state["tasks"][task_id])
    require(task.get("task_id", task_id) == task_id, "WRONG_TASK_ID")
    task["task_id"] = task_id
    require(scope["repo"] == REPO, "WRONG_REPOSITORY")
    require(task["issue"] in scope["issues"] and task["issue"] != scope["spec"], "ISSUE_OUTSIDE_SCOPE")
    require(type(task["pr"]) is int and task["pr"] > 0 and type(task["issue"]) is int, "INVALID_TARGET_NUMBER")
    require(all(isinstance(task[k], str) and SHA.fullmatch(task[k]) for k in ("base", "head")), "INVALID_TARGET_REVISION")
    require(isinstance(task["attempt"], str) and ID.fullmatch(task["attempt"]), "INVALID_ATTEMPT")
    branch = scope["integration_branch"]
    require(isinstance(branch, str) and branch.startswith("spec/") and branch != scope["default_branch"], "DEFAULT_BRANCH_FORBIDDEN")
    require(auth.get("merge_spec") is True and auth.get("close_tasks") is True, "AUTHORIZATION_MISSING")
    require(auth.get("merge_default", False) is False, "DEFAULT_BRANCH_AUTH_NOT_SUPPORTED")
    return scope, task


def read_reports(task):
    expected = {k: task[k] for k in ("task_id", "attempt", "base", "head")}
    reports = []
    checkout = Path(task["source"]["cwd"]).resolve()
    evidence = checkout / ".koe-evidence"
    require(not evidence.is_symlink(), "UNSAFE_EVIDENCE_ROOT")
    for record in task["reports"]:
        relative = Path(record["path"])
        require(not relative.is_absolute() and ".." not in relative.parts, "UNSAFE_REPORT_PATH")
        path = checkout / relative
        try:
            path.resolve().relative_to(evidence.resolve())
        except ValueError:
            raise AdvanceError("REPORT_OUTSIDE_EVIDENCE_ROOT") from None
        report, digest = load_artifact(path, expected, record["sha256"])
        reports.append(report)
    return reports


def evidence_ready(task, reports):
    require(isinstance(task.get("required_checks"), list) and task["required_checks"], "REQUIRED_CHECKS_MISSING")
    require(isinstance(task.get("required_criteria"), dict) and task["required_criteria"], "ACCEPTANCE_MISSING")
    expected = {k: task[k] for k in ("task_id", "attempt", "base", "head")}
    from reports import validate_report
    for report in reports:
        validate_report(report, expected)
    auditors = {}
    checks = {}
    criteria = {}
    for report in reports:
        require(report["status"] == "PASS", "EVIDENCE_NOT_PASS")
        if report["kind"] == "audit":
            reviewer = report["reviewer"]
            require(reviewer not in auditors, "DUPLICATE_REVIEWER")
            auditors[reviewer] = report
        for check in report.get("checks", []):
            require(check["id"] not in checks, "DUPLICATE_CHECK")
            checks[check["id"]] = check
        for criterion in report.get("criteria", []):
            require(criterion["id"] not in criteria, "DUPLICATE_CRITERION")
            criteria[criterion["id"]] = criterion
    require(set(auditors) == {"opus-auditor", "agy-auditor"}, "INDEPENDENT_AUDITS_MISSING")
    digests = [auditors[k].get("artifact_sha256") for k in sorted(auditors)]
    require(all(digests) and digests[0] != digests[1], "INDEPENDENT_AUDIT_ARTIFACTS_MISSING")
    for identifier in task["required_checks"]:
        require(identifier in checks and checks[identifier]["status"] == "PASS", "REQUIRED_CHECK_NOT_PASS")
    for identifier, kind in task["required_criteria"].items():
        require(kind in {"automatic", "manual_observation", "device"}, "INVALID_ACCEPTANCE_KIND")
        item = criteria.get(identifier)
        require(item is not None and item["status"] == "PASS" and item["kind"] == kind, "ACCEPTANCE_NOT_PASS")
    return True


def live_ready(state, task_id, pr, reports):
    scope, task = scope_task(state, task_id)
    require(pr["number"] == task["pr"], "WRONG_PR")
    require(pr["headRefOid"] == task["head"], "REVISION_DRIFT")
    if pr["state"] == "OPEN":
        require(pr["baseRefOid"] == task["base"], "REVISION_DRIFT")
    else:
        require(pr.get("mergeBaseParent") == task["base"], "MERGED_BASE_DIFFERS")
    require(pr["baseRefName"] == scope["integration_branch"], "WRONG_PR_TARGET")
    require(pr["state"] in {"OPEN", "MERGED"}, "PR_NOT_INTEGRABLE")
    evidence_ready(task, reports)
    if any(kind == "device" for kind in task["required_criteria"].values()):
        require(state["authorization"].get("device") is True, "DEVICE_EVIDENCE_NOT_AUTHORIZED")
    checks = pr.get("statusCheckRollup", [])
    require(checks, "LIVE_CI_MISSING")
    required_ci = task.get("required_ci")
    require(isinstance(required_ci, list) and required_ci and all(isinstance(n, str) and n.strip() for n in required_ci), "REQUIRED_CI_NAMES_MISSING")
    statuses = {}
    for check in checks:
        name = check.get("name", check.get("context"))
        statuses.setdefault(name, []).append(check.get("conclusion", check.get("state")))
    require(set(required_ci) <= set(statuses), "REQUIRED_CI_NOT_PRESENT")
    for name, conclusions in statuses.items():
        allowed = {"SUCCESS"} if name in required_ci else {"SUCCESS", "SKIPPED"}
        require(all(conclusion in allowed for conclusion in conclusions), "LIVE_CI_NOT_PASS")
    require(pr.get("reviewDecision", "") in {"", "APPROVED"}, "GITHUB_REVIEW_NOT_APPROVED")
    if pr["state"] == "OPEN":
        require(pr.get("mergeable") == "MERGEABLE" and pr.get("mergeStateStatus") == "CLEAN", "PR_NOT_CLEAN")
    require(pr.get("unresolved_threads") == 0, "UNRESOLVED_REVIEW_THREADS")
    return task


def make_plan(state, task_id, pr, reports):
    task = live_ready(state, task_id, pr, reports)
    previous = []
    plan = []
    for kind in KINDS:
        identifier = bounded_id(task_id, kind, task["head"][:12])
        plan.append({"id": identifier, "task_id": task_id, "kind": RUNTIME_KIND[kind],
                     "depends_on": previous[-1:], "payload": {"stage": kind, "issue": task["issue"], "pr": task["pr"],
                                 "head": task["head"], "base": task["base"]}})
        previous.append(identifier)
    return plan


class GitHub:
    def __init__(self, repo=REPO, run=subprocess.run):
        require(repo == REPO, "WRONG_REPOSITORY")
        self.repo, self.run = repo, run

    def command(self, args):
        try:
            result = self.run(["gh", *args], capture_output=True, text=True, timeout=90, check=False)
        except (OSError, subprocess.SubprocessError):
            raise UncertainError("GITHUB_RESPONSE_UNKNOWN") from None
        if result.returncode:
            raise UncertainError("GITHUB_COMMAND_NOT_CONFIRMED")
        return result.stdout

    def query(self, args):
        try:
            return json.loads(self.command(args))
        except (ValueError, TypeError):
            raise UncertainError("GITHUB_JSON_UNKNOWN") from None

    def pr(self, number):
        value = self.query(["pr", "view", str(number), "--repo", self.repo, "--json",
                           "number,state,isDraft,headRefOid,baseRefOid,baseRefName,mergeable,mergeStateStatus,reviewDecision,statusCheckRollup,mergeCommit"])
        threads = self.query(["api", "graphql", "-f",
            'query=query {repository(owner:"anzchy",name:"getseed-app"){pullRequest(number:' + str(number) + '){reviewThreads(first:100){totalCount nodes{isResolved}}}}}'])
        connection = threads["data"]["repository"]["pullRequest"]["reviewThreads"]
        require(connection["totalCount"] == len(connection["nodes"]), "REVIEW_THREADS_TRUNCATED")
        value["unresolved_threads"] = sum(not n["isResolved"] for n in connection["nodes"])
        if value["state"] == "MERGED":
            merge = (value.get("mergeCommit") or {}).get("oid", "")
            require(isinstance(merge, str) and SHA.fullmatch(merge), "MERGE_COMMIT_MISSING")
            commit = self.query(["api", f"repos/{self.repo}/git/commits/{merge}"])
            parents = commit.get("parents", [])
            require(len(parents) == 2, "UNEXPECTED_MERGE_STRATEGY")
            value["mergeBaseParent"] = parents[0]["sha"]
        return value

    def viewer(self):
        return self.query(["api", "user"])["login"]

    def issue(self, number):
        return self.query(["issue", "view", str(number), "--repo", self.repo, "--json", "number,state,comments"])

    def compare(self, head, merge):
        return self.query(["api", f"repos/{self.repo}/compare/{head}...{merge}"])

    def open_issues(self):
        return self.query(["issue", "list", "--repo", self.repo, "--state", "open", "--limit", "200",
                           "--json", "number,parent,assignees,labels,blockedBy"])


def action_predecessors(state, action):
    for predecessor in action.get("depends_on", []):
        require(state["actions"].get(predecessor, {}).get("status") == "completed", "PREDECESSOR_NOT_COMPLETE")



def bounded_id(*parts):
    value = ".".join(str(part) for part in parts)
    if len(value) <= 128:
        return value
    digest = hashlib.sha256(value.encode()).hexdigest()
    return str(parts[0])[:24] + "." + digest


def issue_has_dispatch(state, issue):
    def reserved(action):
        status = action.get("status")
        if status in {"pending", "running", "completed", "uncertain"}:
            return True
        if status == "blocked":
            result = action.get("result")
            reason = result.get("reason") if isinstance(result, dict) else None
            # Only the runtime's known pre-send failures can release a slot.
            # A task-status edit cannot erase a sent or unknown prompt.
            return reason not in PRESEND_REASONS
        return False
    return any(
        action.get("kind") in {"dispatch", "audit"}
        and reserved(action)
        and state["tasks"].get(action.get("task_id"), {}).get("issue") == issue
        for action in state["actions"].values()
    )


def successor_frontier(state, issue_rows):
    scope = state["scope"]
    ready, blocked, skipped = [], {}, {}
    known = TASK_STATUSES
    for row in issue_rows:
        number = row["number"]
        if number not in scope["issues"] or (row.get("parent") or {}).get("number") != scope["spec"]:
            continue
        blockers = row["blockedBy"]
        require(blockers["totalCount"] == len(blockers["nodes"]), "BLOCKERS_TRUNCATED")
        if row["assignees"]:
            skipped[str(number)] = "GITHUB_ASSIGNED"
            continue
        if "ready-for-agent" not in {x["name"] for x in row["labels"]}:
            skipped[str(number)] = "GITHUB_NOT_READY"
            continue
        if any(item["state"] != "CLOSED" for item in blockers["nodes"]):
            skipped[str(number)] = "OPEN_PREDECESSORS"
            continue
        if issue_has_dispatch(state, number):
            skipped[str(number)] = "ISSUE_ALREADY_RESERVED"
            continue
        tasks = [(identifier, task) for identifier, task in state["tasks"].items()
                 if task.get("issue") == number and task.get("status") != "superseded"]
        if not tasks:
            blocked[str(number)] = "SUCCESSOR_TASK_NOT_CONFIGURED"
        elif any(not isinstance(task.get("status"), str) or task["status"] not in known for _, task in tasks):
            blocked[str(number)] = "SUCCESSOR_STATUS_MISSING_OR_UNKNOWN"
        elif any(task["status"] not in {"pending", "ready"} for _, task in tasks):
            skipped[str(number)] = "TASK_NOT_EXECUTABLE"
        else:
            ready.append(number)
    return {"eligible_issues": sorted(ready), "blocked_issues": blocked, "skipped_issues": skipped}


def eligible_successors(state, issue_rows):
    result = successor_frontier(state, issue_rows)
    require(not result["blocked_issues"], "SUCCESSOR_CONFIGURATION_BLOCKED")
    return result["eligible_issues"]


def acceptance_marker(task_id, head):
    return f"<!-- koe-acceptance:{task_id}:{head} -->"


def execute_action(state, action, gh, reports):
    """Perform one allowlisted action. Callers persist its lease before invoking."""
    action_predecessors(state, action)
    task_id = action["task_id"]
    scope, task = scope_task(state, task_id)
    require(action["payload"]["head"] == task["head"] and action["payload"]["base"] == task["base"], "STALE_ACTION")
    require(action["payload"]["pr"] == task["pr"] and action["payload"]["issue"] == task["issue"], "WRONG_ACTION")
    kind = action["payload"].get("stage", action["kind"])
    require(kind in KINDS and action["kind"] == RUNTIME_KIND[kind], "UNSUPPORTED_ACTION")
    pr = gh.pr(task["pr"])
    live_ready(state, task_id, pr, reports)
    if kind == "merge_spec":
        if pr["state"] == "MERGED":
            return {"reconciled": True, "merge_commit": pr["mergeCommit"]["oid"]}
        if pr["isDraft"]:
            gh.command(["pr", "ready", str(task["pr"]), "--repo", scope["repo"]])
        gh.command(["pr", "merge", str(task["pr"]), "--repo", scope["repo"], "--merge",
                    "--match-head-commit", task["head"]])
        try:
            after = gh.pr(task["pr"])
            if after["state"] != "MERGED" or after["headRefOid"] != task["head"]:
                raise UncertainError("MERGE_NOT_CONFIRMED")
            live_ready(state, task_id, after, reports)
            return {"merge_commit": after["mergeCommit"]["oid"]}
        except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError):
            # The external mutation may have completed even if parsing or any
            # subsequent read-back gate failed. Preserve its lease for reconciliation.
            raise UncertainError("MERGE_READBACK_UNCONFIRMED") from None
    require(pr["state"] == "MERGED", "MERGE_NOT_CONFIRMED")
    if kind == "verify_merge":
        merge = pr["mergeCommit"]["oid"]
        comparison = gh.compare(task["head"], merge)
        require(comparison.get("files") == [] and comparison.get("status") in {"identical", "ahead"}, "MERGED_CONTENT_DIFFERS")
        return {"merge_commit": merge, "content_matches": True}
    if kind == "record_acceptance":
        marker = acceptance_marker(task_id, task["head"])
        issue = gh.issue(task["issue"])
        actor = gh.viewer()
        matches = [c for c in issue["comments"] if marker in c.get("body", "") and c.get("author", {}).get("login") == actor]
        require(len(matches) <= 1, "DUPLICATE_ACCEPTANCE_RECORD")
        if not matches:
            body = (marker + "\n\n已完成本票必验项、双审与固定提交CI核对。"
                    + "\nPR #" + str(task["pr"]) + "，提交 " + task["head"] + "。\n")
            with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", suffix=".md") as file:
                file.write(body)
                file.flush()
                gh.command(["issue", "comment", str(task["issue"]), "--repo", scope["repo"], "--body-file", file.name])
            issue = gh.issue(task["issue"])
            matches = [c for c in issue["comments"] if marker in c.get("body", "") and c.get("author", {}).get("login") == actor]
            if len(matches) != 1:
                raise UncertainError("ACCEPTANCE_RECORD_NOT_CONFIRMED")
        return {"acceptance_recorded": True}
    if kind == "close_issue":
        issue = gh.issue(task["issue"])
        marker = acceptance_marker(task_id, task["head"])
        actor = gh.viewer()
        require(sum(marker in c.get("body", "") and c.get("author", {}).get("login") == actor for c in issue["comments"]) == 1, "ACCEPTANCE_RECORD_MISSING")
        if issue["state"] != "CLOSED":
            gh.command(["issue", "close", str(task["issue"]), "--repo", scope["repo"]])
        if gh.issue(task["issue"])["state"] != "CLOSED":
            raise UncertainError("CLOSE_NOT_CONFIRMED")
        return {"closed": task["issue"]}
    require(gh.issue(task["issue"])["state"] == "CLOSED", "CLOSE_NOT_CONFIRMED")
    frontier = successor_frontier(state, gh.open_issues())
    return {key: value for key, value in frontier.items() if value or key == "eligible_issues"}



def action_readback(action, source="runtime", outcome="not_applied"):
    digest = hashlib.sha256(json.dumps(action["definition"], sort_keys=True,
        separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()
    return {"evidence": {"action_id": action["id"], "kind": action["kind"],
            "outcome": outcome, "source": source, "observed_at": time.time(),
            "attempt_number": action.get("attempt_number", 0), "definition_sha256": digest}}


def resume_local_action(store, action):
    if action["status"] != "blocked":
        return False
    if (action["kind"] == "schedule"
            and (action.get("result") or {}).get("reason") == "SUCCESSOR_CONFIGURATION_BLOCKED"):
        store.resume_blocked(action["id"], action_readback(action))
        return True
    if (action["kind"] in {"dispatch", "audit"}
            and (action.get("result") or {}).get("reason") in PRESEND_REASONS):
        store.resume_blocked(action["id"], action_readback(action, "runtime"))
        return True
    return False


def dispatch_payload(child_id, child, schedule):
    return dict(child["dispatch"], task_id=child_id,
                action_id=bounded_id(child_id, "dispatch"), origin_schedule=schedule["id"])


def enqueue_successors(store, action, result):
    from dispatch import validate_payload
    current = store.load()
    failures = dict(result.get("blocked_issues", {}))
    skipped = dict(result.get("skipped_issues", {}))
    prepared = []
    for issue in result["eligible_issues"]:
        if issue_has_dispatch(current, issue):
            skipped[str(issue)] = "ISSUE_ALREADY_RESERVED"
            continue
        candidates = [(identifier, task) for identifier, task in current["tasks"].items()
                      if task.get("issue") == issue and task.get("status") in {"pending", "ready"}]
        if len(candidates) != 1:
            failures[str(issue)] = "SUCCESSOR_TASK_NOT_UNIQUE"
            continue
        child_id, child = candidates[0]
        if not isinstance(child.get("dispatch"), dict) or not child["dispatch"]:
            failures[str(issue)] = "SUCCESSOR_DISPATCH_NOT_CONFIGURED"
            continue
        payload = dispatch_payload(child_id, child, action)
        try:
            validate_payload(payload)
        except (ValueError, OSError, KeyError, TypeError, AttributeError):
            failures[str(issue)] = "SUCCESSOR_DISPATCH_INVALID"
            continue
        prior = current["actions"].get(payload["action_id"])
        if prior:
            if prior["status"] == "blocked":
                old = {k: v for k, v in prior["payload"].items() if k != "origin_schedule"}
                fresh = {k: v for k, v in payload.items() if k != "origin_schedule"}
                if old != fresh:
                    failures[str(issue)] = "DISPATCH_CONFIGURATION_REQUIRES_SUPERSESSION"
                    continue
                prepared.append((issue, child_id, child, payload, prior))
            else:
                skipped[str(issue)] = "ISSUE_ALREADY_RESERVED"
            continue
        prepared.append((issue, child_id, child, payload, None))
    # Invalid configurations are not registered. Healthy siblings are independent.
    enqueued = []
    for issue, child_id, child, payload, prior in prepared:
        try:
            if prior:
                if not resume_local_action(store, store.load()["actions"][prior["id"]]):
                    failures[str(issue)] = "DISPATCH_BLOCK_REQUIRES_RECONCILIATION"
                    continue
                enqueued.append(prior["id"])
                continue
            if issue_has_dispatch(store.load(), issue):
                skipped[str(issue)] = "ISSUE_ALREADY_RESERVED"
                continue
            next_action = {"id": payload["action_id"], "task_id": child_id, "kind": "dispatch",
                           "depends_on": list(action.get("depends_on", [])), "payload": payload}
            event = {"id": bounded_id(action["id"], "ready", child_id), "task_id": child_id,
                     "kind": "successors_ready"}
            event.update({k: child[k] for k in ("attempt", "source", "base", "head") if k in child})
            store.accept_event(event, [next_action])
            enqueued.append(next_action["id"])
        except (ValueError, OSError, KeyError, TypeError, AttributeError):
            if issue_has_dispatch(store.load(), issue):
                skipped[str(issue)] = "ISSUE_ALREADY_RESERVED"
            else:
                failures[str(issue)] = "SUCCESSOR_REGISTRATION_BLOCKED"
    result.update(dispatch_actions=enqueued, blocked_issues=failures, skipped_issues=skipped)
    return result


def advance_once(store, action_id, owner, gh, execute=False):
    """Plan is read-only. Execute persists a claim before any external mutation."""
    state = store.load()
    action = state["actions"][action_id]
    if action["kind"] in {"dispatch", "audit"}:
        if not execute:
            return {"mode": "dry_run", "action": action["kind"], "requires_preflight": True}
        from dispatch import execute_dispatch
        payload = dict(action["payload"], action_id=action["id"], task_id=action["task_id"])
        return execute_dispatch(payload, store, owner)
    task = dict(state["tasks"][action["task_id"]], task_id=action["task_id"])
    reports = read_reports(task)
    if not execute:
        action_predecessors(state, action)
        live_ready(state, action["task_id"], gh.pr(action["payload"]["pr"]), reports)
        return {"mode": "dry_run", "action": action["kind"], "ready": True}
    store.claim(action_id, owner)
    try:
        result = execute_action(store.load(), action, gh, reports)
        if action["payload"].get("stage") == "schedule_successors":
            result = enqueue_successors(store, action, result)
            if result["blocked_issues"]:
                store.block(action_id, owner, "SUCCESSOR_CONFIGURATION_BLOCKED")
                return result
        store.complete(action_id, owner, result)
    except UncertainError:
        raise
    except (ValueError, KeyError, TypeError, OSError):
        store.block(action_id, owner, "GATE_BLOCKED")
        raise
    return result


def reconcile_pending(store, gh, task_id):
    """Reconcile observed results only. An absent comment is not safe to replay."""
    repaired = []
    state = store.load()
    for identifier, action in state["actions"].items():
        if action["status"] != "uncertain" or action["task_id"] != task_id:
            continue
        stage = action["payload"].get("stage")
        if stage not in {"merge_spec", "record_acceptance", "close_issue"}:
            continue
        scope, task = scope_task(state, task_id)
        reports = read_reports(dict(task, task_id=task_id))
        live = gh.pr(task["pr"])
        live_ready(state, task_id, live, reports)
        outcome = None
        details = {}
        if stage == "merge_spec":
            if live["state"] == "MERGED":
                outcome = "applied"
                details["merge_commit"] = live["mergeCommit"]["oid"]
            elif live["state"] == "OPEN":
                # GitHub merging the same PR with --match-head-commit is idempotent.
                outcome = "not_applied"
        else:
            issue = gh.issue(task["issue"])
            if stage == "close_issue":
                outcome = "applied" if issue["state"] == "CLOSED" else "not_applied"
            else:
                marker = acceptance_marker(task_id, task["head"])
                actor = gh.viewer()
                count = sum(marker in c.get("body", "") and c.get("author", {}).get("login") == actor for c in issue["comments"])
                if count == 1:
                    outcome = "applied"
                elif count > 1:
                    outcome = "blocked"
        if outcome:
            details.update(action_readback(action, "gh", outcome))
            store.reconcile(identifier, outcome, details)
            repaired.append(identifier)
    return repaired


def advance_run(store, task_id, gh, owner, execute=False):
    if execute:
        store.recover()
        reconcile_pending(store, gh, task_id)
    state = store.load()
    task = dict(state["tasks"][task_id], task_id=task_id)
    plan = make_plan(state, task_id, gh.pr(task["pr"]), read_reports(task))
    if not execute:
        return {"mode": "dry_run", "actions": plan}
    event = {"id": bounded_id(task_id, "integration", task["attempt"], task["head"][:12]),
             "task_id": task_id, "kind": "acceptance_ready"}
    event.update({k: task[k] for k in ("attempt", "source", "base", "head") if k in task})
    store.accept_event(event, plan)
    plan_ids = {action["id"] for action in plan}
    schedule_ids = {identifier for identifier, action in store.load()["actions"].items()
                    if action["task_id"] == task_id and action["kind"] == "schedule"
                    and action["payload"].get("stage") == "schedule_successors"
                    and action["payload"].get("head") == task["head"]
                    and action["payload"].get("base") == task["base"]}
    allowed = plan_ids | schedule_ids
    for identifier, action in store.load()["actions"].items():
        if action["kind"] == "dispatch" and (action["payload"].get("origin_schedule") in schedule_ids
                or any(dep in schedule_ids for dep in action.get("depends_on", []))):
            allowed.add(identifier)
    for identifier in list(allowed):
        action = store.load()["actions"][identifier]
        if action["status"] != "blocked":
            continue
        if action["kind"] == "dispatch":
            metadata = store.load()["tasks"][action["task_id"]]
            if not isinstance(metadata.get("dispatch"), dict):
                continue
            wanted = dict(metadata["dispatch"], task_id=action["task_id"], action_id=action["id"])
            existing = {k: v for k, v in action["payload"].items() if k != "origin_schedule"}
            if wanted != existing:
                continue
            try:
                from dispatch import validate_payload
                validate_payload(wanted)
            except (ValueError, OSError, KeyError, TypeError, AttributeError):
                continue
        try:
            resume_local_action(store, action)
        except (ValueError, OSError):
            # Unsafe or stale replay remains blocked and is reported below.
            pass
    # A completed schedule is immutable. A newly configured round gets its own
    # durable frontier refresh instead of changing an old event's action list.
    latest = store.load()
    if schedule_ids and all(latest["actions"][identifier]["status"] in {"completed", "superseded"}
                            for identifier in schedule_ids):
        frontier = successor_frontier(latest, gh.open_issues())
        if frontier["eligible_issues"] or frontier["blocked_issues"]:
            configuration = {identifier: {"status": item.get("status"), "dispatch": item.get("dispatch")}
                             for identifier, item in latest["tasks"].items()
                             if item.get("issue") in latest["scope"]["issues"]}
            digest = hashlib.sha256(json.dumps({"configuration": configuration, "frontier": frontier},
                sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()).hexdigest()[:24]
            refresh = {"id": bounded_id(task_id, "schedule_refresh", task["head"][:12], digest),
                       "task_id": task_id, "kind": "schedule",
                       "depends_on": list(plan[-1]["depends_on"]),
                       "payload": dict(plan[-1]["payload"], refresh=digest)}
            refreshed = {"id": bounded_id(task_id, "frontier", digest), "task_id": task_id,
                         "kind": "frontier_changed"}
            refreshed.update({k: task[k] for k in ("attempt", "source", "base", "head") if k in task})
            store.accept_event(refreshed, [refresh])
            allowed.add(refresh["id"])
    completed, blocked_issues, skipped_issues = [], {}, {}
    for count in range(100):
        pending = [a for a in store.pending_actions() if a["id"] in allowed]
        if not pending:
            snapshot = store.load()
            unfinished = [identifier for identifier in allowed
                          if snapshot["actions"][identifier]["status"] not in {"completed", "superseded"}]
            reasons = {identifier: (snapshot["actions"][identifier].get("result") or {}).get(
                "reason", snapshot["actions"][identifier]["status"]) for identifier in unfinished}
            return {"mode": "execute", "status": "blocked" if unfinished else "completed",
                    "completed_actions": completed, "pending_reconciliation": sorted(unfinished),
                    "blocked_issues": blocked_issues, "skipped_issues": skipped_issues,
                    "blocked_actions": reasons}
        action = pending[0]
        instance = bounded_id(owner, uuid.uuid4().hex)
        try:
            result = advance_once(store, action["id"], instance, gh, execute=True)
        except (ValueError, OSError, KeyError, TypeError, AttributeError):
            if action["kind"] not in {"dispatch", "audit"}:
                raise
            # An invalid legacy payload must not strand healthy siblings. A
            # claimed external action remains unresolved for evidence-based
            # recovery; an unclaimed failure has not reached the send boundary.
            failed = store.load()["actions"][action["id"]]
            if failed["status"] == "pending":
                store.claim(action["id"], instance)
                store.block(action["id"], instance, "DISPATCH_EXECUTION_EXCEPTION")
            result = {"state": "blocked", "reason": "DISPATCH_EXECUTION_EXCEPTION"}
        if action["payload"].get("stage") == "schedule_successors":
            allowed.update(result.get("dispatch_actions", []))
            blocked_issues.update(result.get("blocked_issues", {}))
            skipped_issues.update(result.get("skipped_issues", {}))
        persisted = store.load()["actions"][action["id"]]
        if persisted["status"] == "completed":
            completed.append(action["id"])
        elif persisted["status"] == "pending":
            raise AdvanceError("ACTION_NOT_SETTLED")
        # A healthy sibling can continue even when another action is blocked.
    raise AdvanceError("ACTION_BUDGET_EXCEEDED")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", type=Path, required=True)
    parser.add_argument("--task", required=True)
    parser.add_argument("--action")
    parser.add_argument("--owner", default="delegator")
    parser.add_argument("--execute", action="store_true")
    args = parser.parse_args()
    from runtime import RunStore
    store = RunStore(args.store)
    state = store.load()
    task = state["tasks"][args.task]
    gh = GitHub()
    if args.action:
        result = advance_once(store, args.action, args.owner, gh, args.execute)
    else:
        result = advance_run(store, args.task, gh, args.owner, args.execute)
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    if args.execute:
        return 0 if result.get("status") == "completed" or (args.action and store.load()["actions"][args.action]["status"] == "completed") else 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (AdvanceError, ReportError, OSError, KeyError, TypeError, ValueError):
        print('{"status":"BLOCKED","reason":"GATE_OR_RECONCILIATION_REQUIRED"}', file=sys.stderr)
        sys.exit(1)
