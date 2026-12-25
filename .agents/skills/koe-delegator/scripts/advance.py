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
        identifier = f"{task_id}.{kind}.{task['head'][:12]}"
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



def issue_has_dispatch(state, issue):
    # The durable action wins over stale task status and delayed GitHub assignment.
    # Pending or blocked reservations also need reconciliation, not a second send.
    return any(
        action.get("kind") in {"dispatch", "audit"}
        and action.get("status") in {"pending", "running", "completed", "uncertain", "blocked"}
        and state["tasks"].get(action.get("task_id"), {}).get("issue") == issue
        for action in state["actions"].values()
    )

def eligible_successors(state, issue_rows):
    scope = state["scope"]
    result = []
    for row in issue_rows:
        n = row["number"]
        if n not in scope["issues"] or (row.get("parent") or {}).get("number") != scope["spec"]:
            continue
        blockers = row["blockedBy"]
        require(blockers["totalCount"] == len(blockers["nodes"]), "BLOCKERS_TRUNCATED")
        if row["assignees"] or "ready-for-agent" not in {x["name"] for x in row["labels"]}:
            continue
        if any(n["state"] != "CLOSED" for n in blockers["nodes"]):
            continue
        if issue_has_dispatch(state, n):
            continue
        if any(t.get("issue") == n and t.get("status") not in {"pending", "ready"} for t in state["tasks"].values()):
            continue
        result.append(n)
    return sorted(result)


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
    return {"eligible_issues": eligible_successors(state, gh.open_issues())}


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
            current = store.load()
            followups = []
            # Validate the complete successor set before writing the first event.
            for issue in result["eligible_issues"]:
                if issue_has_dispatch(current, issue):
                    continue
                candidates = [(task_id, task) for task_id, task in current["tasks"].items()
                              if task.get("issue") == issue and task.get("status") in {"pending", "ready"}
                              and isinstance(task.get("dispatch"), dict) and task["dispatch"]]
                require(len(candidates) == 1, "SUCCESSOR_DISPATCH_NOT_CONFIGURED")
                child_id, child = candidates[0]
                next_action = {"id": f"{child_id}.dispatch", "task_id": child_id, "kind": "dispatch",
                               "depends_on": [action_id],
                               "payload": dict(child["dispatch"], task_id=child_id,
                                               action_id=f"{child_id}.dispatch")}
                event = {"id": action_id + ".ready." + child_id,
                         "task_id": child_id, "kind": "successors_ready"}
                event.update({k: child[k] for k in ("attempt", "source", "base", "head") if k in child})
                followups.append((issue, event, next_action))
            for issue, event, next_action in followups:
                if issue_has_dispatch(store.load(), issue):
                    continue
                # Follow-up is durable before completion, so recovery cannot lose it.
                try:
                    store.accept_event(event, [next_action])
                except ValueError:
                    # Another predecessor can reserve this issue after our read.
                    # Its existing immutable dispatch remains authoritative.
                    if not issue_has_dispatch(store.load(), issue):
                        raise
        store.complete(action_id, owner, result)
    except UncertainError:
        # Retain the external lease. recover() will require read-back reconciliation.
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
            details["evidence"] = dict(action_id=identifier, kind=action["kind"],
                outcome=outcome, source="gh", observed_at=time.time())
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
    event = {"id": f"{task_id}.integration.{task['attempt']}.{task['head'][:12]}",
             "task_id": task_id, "kind": "acceptance_ready"}
    event.update({k: task[k] for k in ("attempt", "source", "base", "head") if k in task})
    store.accept_event(event, plan)
    allowed = {action["id"] for action in plan}
    for identifier, action in store.load()["actions"].items():
        if action["kind"] == "dispatch" and any(dep in allowed for dep in action.get("depends_on", [])):
            allowed.add(identifier)
    completed = []
    for count in range(100):
        pending = [a for a in store.pending_actions() if a["id"] in allowed]
        if not pending:
            snapshot = store.load()
            unfinished = [identifier for identifier in allowed
                          if snapshot["actions"][identifier]["status"] != "completed"]
            return {"mode": "execute", "status": "blocked" if unfinished else "completed",
                    "completed_actions": completed, "pending_reconciliation": sorted(unfinished)}
        action = pending[0]
        result = advance_once(store, action["id"], owner + "." + uuid.uuid4().hex, gh, execute=True)
        persisted = store.load()["actions"][action["id"]]
        if persisted["status"] != "completed":
            remaining = sorted(identifier for identifier in allowed
                               if store.load()["actions"][identifier]["status"] != "completed")
            return {"mode": "execute", "status": "blocked",
                    "completed_actions": completed, "pending_reconciliation": remaining}
        completed.append(action["id"])
        if action["payload"].get("stage") == "schedule_successors":
            current = store.load()
            for identifier, item in current["actions"].items():
                if item["kind"] == "dispatch" and action["id"] in item.get("depends_on", []):
                    allowed.add(identifier)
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
