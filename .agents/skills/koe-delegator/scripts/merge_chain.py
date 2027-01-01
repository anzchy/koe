#!/usr/bin/env python3
"""Merge audited ticket branches into the default branch, one after another.

Without --merge this only checks: it fetches, reads GitHub and prints each ticket's state.
--merge merges master into the branch, pushes, opens the PR, waits for CI and merges. Giving
it is the user's decision for this plan; no report or ticket can stand in for it.

Plan (paths are relative to the plan file):
  {"repo": "OWNER/NAME", "target": "master", "tickets": [
    {"issue": 1, "worktree": "...", "branch": "task/1-x", "audited": "<40 hex>",
     "opus": "report.md", "agy": "report.md", "registered": true,
     "pr": null, "title": "...", "body_file": "body.md", "after": [], "trailer": "..."}]}
`after` names tickets of an earlier plan; within a plan each ticket follows the one before it.

Progress is one JSON file per ticket in the state directory. Later steps read only that file,
never a log. A stopped run can be started again; finished writes are read back, not repeated."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

from agent_session import Stop, report_text_ended, say
from dispatch import atomic

SHA = re.compile(r"[0-9a-f]{40}")
CLOSES = re.compile(r"(?<![a-z0-9_])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)(?::\s*|\s+)"
                    r"(?:(?:[\w.-]+/[\w.-]+)?#|GH-|https?://\S+/(?:issues|pull)/)\d+", re.I)
# The line in a report that says what was audited: "- head：`<40 hex>`", also with **head**.
HEAD = re.compile(r"^[ \t]*(?:[-*+][ \t]+)?(?:\*\*|`)?head(?:\*\*|`)?[ \t]*[:：][ \t]*(?:\*\*)?[ \t]*`?([0-9a-f]{40})(?![0-9a-f])", re.I | re.M)
MIN_CHECKS = 10
# GitHub lists these two only after the jobs before them have ended, so a count is not enough.
FINAL_CHECKS = ("P1 final status", "Delegator final status")
# Answers after which the merge certainly did not happen. Anything else stays UNKNOWN.
REFUSED = re.compile(r"head branch was modified|is not mergeable", re.I)
TRIES = 6
FIELDS = {"issue", "worktree", "branch", "audited", "opus", "agy", "registered", "pr", "title", "body_file", "after", "trailer"}


def merge_message(target, ticket):
    return "Merge %s into %s" % (target, ticket["branch"]) + ("\n\n" + ticket["trailer"] if ticket.get("trailer") else "")


def load_plan(value, folder):
    """Return the plan with absolute paths, and every problem in it."""
    problems, tickets, seen = [], [], set()
    if not isinstance(value, dict) or not isinstance(value.get("tickets"), list) or not value["tickets"]:
        return None, ["the plan lists no tickets"]
    if not isinstance(value.get("repo"), str) or not re.fullmatch(r"[\w.-]+/[\w.-]+", value["repo"]):
        problems.append("repo must be OWNER/NAME")
    if not isinstance(value.get("target"), str) or not re.fullmatch(r"\w[\w./-]*", value["target"]):
        problems.append("target must be a branch name")
    for number, item in enumerate(value["tickets"], 1):
        if not isinstance(item, dict) or type(item.get("issue")) is not int or item["issue"] < 1 or item["issue"] in seen:
            problems.append("ticket %d: needs its own issue number" % number)
            continue
        ticket, found = dict(item), []
        seen.add(item["issue"])
        found += ["unknown field " + key for key in sorted(set(item) - FIELDS)]
        if not isinstance(item.get("audited"), str) or not SHA.fullmatch(item["audited"]):
            found.append("audited must be a full commit")
        if (not isinstance(item.get("branch"), str) or not re.fullmatch(r"\w[\w./-]*", item["branch"])
                or item["branch"] == value.get("target")):
            found.append("branch must be the ticket's own branch")
        for key in ("worktree", "opus", "agy"):
            if not isinstance(item.get(key), str) or not item[key]:
                found.append(key + " must be a path")
            else:
                ticket[key] = (Path(folder) / item[key]).resolve()
        if isinstance(ticket.get("worktree"), Path) and not ticket["worktree"].is_dir():
            found.append("worktree does not exist")
        if ticket.get("opus") == ticket.get("agy"):
            found.append("opus and agy are the same report")
        if item.get("registered") is not True:
            found.append("registered must be true: the delivery policy needs the ticket registered before work starts")
        if item.get("pr") is not None and (type(item["pr"]) is not int or item["pr"] < 1):
            found.append("pr must be a number or null")
        if item.get("pr") is None:
            if not isinstance(item.get("title"), str) or not item["title"].strip():
                found.append("title is needed to open the PR")
            try:
                ticket["body_file"] = (Path(folder) / item["body_file"]).resolve()
                body = ticket["body_file"].read_text(encoding="utf-8")
                if CLOSES.search(body + "\n" + str(item.get("title"))):
                    found.append("the PR text would close an issue")
            except (OSError, UnicodeError, KeyError, TypeError):
                found.append("body_file is needed to open the PR")
        if item.get("trailer") is not None and not isinstance(item["trailer"], str):
            found.append("trailer must be text")
        elif CLOSES.search(merge_message(value.get("target"), dict(branch="", trailer=item.get("trailer")))):
            found.append("the trailer would close an issue")
        ticket.setdefault("after", [])
        if not isinstance(ticket["after"], list) or not all(type(n) is int for n in ticket["after"]):
            found.append("after must list issue numbers")
        problems += ["#%d: %s" % (item["issue"], text) for text in found]
        tickets.append(ticket)
    return dict(value, tickets=tickets), problems


def audit_problems(ticket):
    """Both reports must start with PASS, say that head is the audited commit, have ended and be two reports."""
    problems, texts = [], []
    for key in ("opus", "agy"):
        try:
            text = ticket[key].read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            problems.append("%s report cannot be read" % key)
            continue
        texts.append(text)
        if text.splitlines()[:1] != ["VERDICT: PASS"]:
            problems.append("%s report is not a PASS" % key)
        # A stacked ticket's report names this commit as its base, so only the head line counts.
        if {found.lower() for found in HEAD.findall(text)} != {ticket["audited"]}:
            problems.append("%s report does not say that head is the audited commit" % key)
        if not report_text_ended(text):
            problems.append("%s report has not ended" % key)
    if len(texts) == 2 and texts[0] == texts[1]:
        problems.append("both reports are the same text")
    return problems


def missing_checks(checks):
    return [name for name in FINAL_CHECKS if name not in {row[0] for row in checks}]


def audits_ended(ticket):
    try:
        return all(report_text_ended(ticket[key].read_text(encoding="utf-8")) for key in ("opus", "agy"))
    except (OSError, UnicodeError):
        return False


def invoke(argv):
    return subprocess.run(argv, text=True, capture_output=True, timeout=300, check=False,
                          env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))


class Chain:
    def __init__(self, plan, state, run=invoke, clock=time.monotonic, sleep=time.sleep, report=say, wait=0, ci_limit=7200):
        self.repo, self.target, self.tickets = plan["repo"], plan["target"], plan["tickets"]
        self.state, self.run, self.clock, self.sleep, self.report = Path(state), run, clock, sleep, report
        self.wait, self.ci_limit = wait, ci_limit

    # Reading. A failed query is QUERY_FAILED; an empty answer is a value.

    def call(self, argv):
        try:
            return self.run(argv)
        except (OSError, subprocess.SubprocessError) as error:
            return subprocess.CompletedProcess(argv, -1, "", type(error).__name__)

    def ask(self, argv, parse):
        reason = ""
        for attempt in range(TRIES):
            if attempt:
                self.sleep(10)
            answer = self.call(argv)
            try:
                return parse(answer)
            except (ValueError, KeyError, TypeError):
                reason = (answer.stderr.strip().splitlines() or ["exit %s" % answer.returncode])[0]
        raise Stop("QUERY_FAILED", "%s: %s" % (" ".join(argv[:3]), reason))

    def gh(self, *words, parse=lambda value: value):
        def read(answer):
            if answer.returncode:
                raise ValueError
            return parse(json.loads(answer.stdout))
        return self.ask(["gh", *words], read)

    def view(self, pr):
        fields = "number,title,body,state,isDraft,baseRefName,headRefOid,closingIssuesReferences,mergeCommit"
        return self.gh("pr", "view", str(pr), "-R", self.repo, "--json", fields, parse=lambda v: dict(
            state=v["state"], draft=v["isDraft"], target=v["baseRefName"], head=v["headRefOid"],
            closes=len(v["closingIssuesReferences"]) + bool(CLOSES.search(v["title"] + "\n" + (v["body"] or ""))), merge=(v["mergeCommit"] or {}).get("oid")))

    def checks(self, pr):
        def read(answer):
            if answer.returncode and "no checks reported" in answer.stderr:
                return []
            # gh exits with 8 while checks are pending and still prints them.
            if answer.returncode not in (0, 8):
                raise ValueError
            return [(row["name"], row["bucket"]) for row in json.loads(answer.stdout)]
        return self.ask(["gh", "pr", "checks", str(pr), "-R", self.repo, "--json", "name,bucket"], read)

    def find_pr(self, ticket):
        rows = self.gh("pr", "list", "-R", self.repo, "--head", ticket["branch"], "--base", self.target,
                       "--state", "open", "--json", "number", parse=lambda v: [row["number"] for row in v])
        if len(rows) > 1:
            raise Stop("PR_CHANGED", "several open PRs for " + ticket["branch"])
        return rows[0] if rows else None

    def live_target(self):
        return self.gh("api", "repos/%s/branches/%s" % (self.repo, self.target), parse=lambda v: v["commit"]["sha"])

    def git(self, ticket, *words, accept=(0,)):
        answer = self.call(["git", "-C", str(ticket["worktree"]), *words])
        if answer.returncode not in accept:
            detail = (answer.stderr.strip().splitlines() or ["exit %s" % answer.returncode])[0]
            raise Stop("GIT_FAILED", "%s: %s" % (words[0], detail))
        return answer if len(accept) > 1 else answer.stdout.strip()

    def tree(self, ticket, commit):
        return self.git(ticket, "rev-parse", "--verify", commit + "^{tree}")

    def contains(self, ticket, old, new):
        return self.git(ticket, "merge-base", "--is-ancestor", old, new, accept=(0, 1)).returncode == 0

    def refuse_closing(self, ticket, base, head):
        """GitHub also closes issues named in commits that reach the default branch."""
        text = self.git(ticket, "log", "--no-show-signature", "--format=%h%n%B%x00", "%s..%s" % (base, head))
        found = [entry.split()[0] for entry in text.split("\0") if CLOSES.search(entry)]
        if found:
            raise Stop("COMMIT_CLOSES_ISSUE", "the message of " + ", ".join(found))

    def remote_branch(self, ticket):
        """The published commit, or None when the branch was never pushed."""
        def read(answer):
            if answer.returncode:
                raise ValueError
            return answer.stdout.split()[0] if answer.stdout.strip() else None
        return self.ask(["git", "-C", str(ticket["worktree"]), "ls-remote", "origin", "refs/heads/" + ticket["branch"]], read)

    def fetch_target(self, ticket):
        """The target commit, when GitHub and the fetched copy agree on it."""
        def read(answer):
            if answer.returncode:
                raise ValueError
        self.ask(["git", "-C", str(ticket["worktree"]), "fetch", "-q", "origin"], read)
        base = self.git(ticket, "rev-parse", "--verify", "refs/remotes/origin/" + self.target)
        if base != self.live_target():
            raise Stop("MASTER_MOVED", "%s changed while it was read" % self.target)
        return base

    # State files

    def path(self, issue):
        return self.state / ("%d.json" % issue)

    def load(self, issue):
        try:
            value = json.loads(self.path(issue).read_text(encoding="utf-8"))
            if value["schema"] != 1 or value["issue"] != issue or value["repo"] != self.repo:
                raise ValueError
            return value
        except FileNotFoundError:
            return None
        except (OSError, ValueError, KeyError, TypeError):
            raise Stop("STATE_UNREADABLE", str(self.path(issue))) from None

    def save(self, record, step, result="WORKING", **values):
        now = time.strftime("%Y-%m-%dT%H:%M:%S%z")
        record.update(values, step=step, result=result, at=now)
        record["steps"].append(dict(step=step, result=result, at=now))
        atomic(self.path(record["issue"]), record)
        self.report("#%d %s %s" % (record["issue"], step, result))

    def open_record(self, ticket):
        record = self.load(ticket["issue"])
        if record is not None and record["audited"] != ticket["audited"]:
            if record["result"] in ("MERGED", "UNKNOWN"):
                raise Stop("STATE_CONFLICT", "#%d is %s with another commit" % (ticket["issue"], record["result"]))
            os.replace(self.path(ticket["issue"]), self.state / ("%d-%s-%d.json" % (
                ticket["issue"], record["audited"][:12], time.time_ns())))
            record = None
        return record or dict(schema=1, issue=ticket["issue"], repo=self.repo, branch=ticket["branch"], audited=ticket["audited"],
                              pr=ticket.get("pr"), head=None, base=None, merge_commit=None, steps=[])

    # Conditions shared by both modes

    def start_commit(self, ticket, record):
        """Where the branch may continue from without dropping anyone's commits."""
        if self.git(ticket, "status", "--porcelain"):
            raise Stop("WORKTREE_NOT_CLEAN", str(ticket["worktree"]))
        local = self.git(ticket, "rev-parse", "-q", "--verify", "refs/heads/" + ticket["branch"], accept=(0, 1)).stdout.strip()
        remote = self.remote_branch(ticket)
        own = (record or {}).get("head")
        start = own if own and own in (local, remote) else ticket["audited"]
        for place, commit in (("local", local), ("remote", remote)):
            if commit and not self.contains(ticket, commit, start):
                raise Stop("BRANCH_HAS_OTHER_COMMITS", "%s %s is not part of %s" % (place, ticket["branch"], start))
        return start

    def same_files(self, ticket, commit):
        if self.tree(ticket, commit) != self.tree(ticket, ticket["audited"]):
            raise Stop("FILES_DIFFER", "%s does not have the files of the audited commit" % commit)

    def preview(self, ticket, start, base):
        """Merge in memory; the worktree and the branch stay as they are."""
        if self.contains(ticket, base, start):
            return self.same_files(ticket, start)
        answer = self.git(ticket, "merge-tree", "--write-tree", start, base, accept=(0, 1))
        if answer.returncode:
            raise Stop("CONFLICT", "%s conflicts with %s" % (ticket["branch"], self.target))
        if answer.stdout.split()[0] != self.tree(ticket, ticket["audited"]):
            raise Stop("FILES_DIFFER", "merging %s changes the audited files" % self.target)

    def gate(self, ticket, pr, head, base):
        """Everything that must hold at the moment of merging."""
        problems = audit_problems(ticket)
        if problems:
            raise Stop("AUDIT_NOT_PASSED", "; ".join(problems))
        self.same_files(ticket, head)
        self.refuse_closing(ticket, base, head)
        if not self.contains(ticket, base, head):
            raise Stop("MASTER_MISSING", "%s does not contain %s" % (head, base))
        checks = self.checks(pr)
        bad = ["%s=%s" % row for row in checks if row[1] != "pass"]
        bad += [name + "=missing" for name in missing_checks(checks)]
        if len(checks) < MIN_CHECKS or bad:
            raise Stop("CI_NOT_GREEN", "%d checks; not passed: %s" % (len(checks), ", ".join(bad) or "none"))
        now = self.view(pr)
        if (now["state"], now["target"], now["head"], now["closes"]) != ("OPEN", self.target, head, 0):
            raise Stop("PR_CHANGED", "state %(state)s, target %(target)s, head %(head)s, issues it would close: %(closes)d" % now)
        if self.live_target() != base:
            raise Stop("MASTER_MOVED", "%s is no longer %s" % (self.target, base))
        return now

    def check(self):
        """Report every ticket. Writes nothing except fetched objects."""
        rows = []
        for ticket in self.tickets:
            row = dict(issue=ticket["issue"], status="CAN_START", problems=[], pr=None)
            rows.append(row)
            try:
                record = self.load(ticket["issue"])
                if record and record["result"] == "MERGED" and record["audited"] == ticket["audited"]:
                    row.update(status="MERGED", pr=record["pr"])
                    continue
                row["problems"] += audit_problems(ticket)
                row["problems"] += ["#%d is not merged" % n for n in ticket["after"] if (self.load(n) or {}).get("result") != "MERGED"]
                base = self.fetch_target(ticket)
                row["pr"] = ticket.get("pr") or self.find_pr(ticket)
                start = self.start_commit(ticket, record)
                self.refuse_closing(ticket, base, start)
                self.preview(ticket, start, base)
                if row["pr"]:
                    now = self.view(row["pr"])
                    if now["closes"]:
                        row["problems"].append("the PR closes an issue")
                    if now["head"] == start and self.contains(ticket, base, start) and not row["problems"]:
                        self.gate(ticket, row["pr"], start, base)
                        row["status"] = "READY"
            except Stop as error:
                row["problems"].append(str(error))
                if error.code == "QUERY_FAILED":
                    row["status"] = "UNKNOWN"
            if row["problems"] and row["status"] != "UNKNOWN":
                row["status"] = "BLOCKED"
        return rows

    # Merging

    def wait_for(self, ready, code, detail):
        started = self.clock()
        while not ready():
            if self.clock() - started >= self.wait:
                raise Stop(code, "%s; waited %ds" % (detail, self.wait))
            self.sleep(15)

    def wait_previous(self, issue):
        def merged():
            record = self.load(issue)
            if record and record.get("result") in ("STOPPED", "UNKNOWN"):
                raise Stop("PREVIOUS_STOPPED", "#%d is %s" % (issue, record["result"]))
            return bool(record) and record.get("result") == "MERGED"
        self.wait_for(merged, "PREVIOUS_TIME_LIMIT", "#%d is not merged" % issue)

    def wait_ci(self, pr, head):
        started, last = self.clock(), None
        while True:
            try:
                now = self.view(pr)["head"]
                if now != head:
                    last = Stop("CI_TIME_LIMIT", "the PR still shows %s" % now)
                else:
                    checks = self.checks(pr)
                    failed = [name for name, bucket in checks if bucket in ("fail", "cancel")]
                    if failed:
                        raise Stop("CI_FAILED", ", ".join(failed))
                    pending = [name for name, bucket in checks if bucket == "pending"]
                    missing = missing_checks(checks)
                    if len(checks) >= MIN_CHECKS and not pending and not missing:
                        return
                    last = Stop("CI_TIME_LIMIT", "%d checks, %d pending, missing: %s" % (
                        len(checks), len(pending), ", ".join(missing) or "none"))
            except Stop as error:
                if error.code != "QUERY_FAILED":
                    raise
                last = error
            if self.clock() - started >= self.ci_limit:
                raise last
            self.sleep(20)

    def publish(self, ticket, record, base):
        """Put the audited files on top of the current target and push them."""
        branch = ticket["branch"]
        start = self.start_commit(ticket, record)
        self.refuse_closing(ticket, base, start)
        self.preview(ticket, start, base)
        self.git(ticket, "checkout", "-q", "-B", branch, start)
        if not self.contains(ticket, base, start):
            self.git(ticket, "merge", "-q", "--no-ff", "-m", merge_message(self.target, ticket), base)
        head = self.git(ticket, "rev-parse", "HEAD")
        self.same_files(ticket, head)
        self.save(record, "prepared", head=head, base=base)
        for attempt in range(TRIES):
            if self.remote_branch(ticket) == head:
                return head
            if attempt:
                self.sleep(10)
            self.call(["git", "-C", str(ticket["worktree"]), "push", "-q", "origin", "%s:refs/heads/%s" % (head, branch)])
        if self.remote_branch(ticket) != head:
            raise Stop("PUSH_FAILED", branch)
        return head

    def open_pr(self, ticket):
        found = self.find_pr(ticket)
        if found is None:
            self.call(["gh", "pr", "create", "-R", self.repo, "--head", ticket["branch"], "--base", self.target,
                       "--title", ticket["title"], "--body-file", str(ticket["body_file"])])
            found = self.find_pr(ticket)
        if found is None:
            raise Stop("PR_NOT_CREATED", ticket["branch"])
        return found

    def comment(self, ticket, pr, head):
        mark = "<!-- koe-merge:%s -->" % head
        bodies = self.gh("pr", "view", str(pr), "-R", self.repo, "--json", "comments",
                         parse=lambda v: [row["body"] for row in v["comments"]])
        if any(mark in body for body in bodies):
            return
        text = ("本票在开工前已完成交付登记。两位审核者对 `%s` 都给出 PASS，最终提交 `%s` 的文件与它逐字节相同，"
                "目标 CI 全部通过。\n\n%s" % (ticket["audited"][:7], head[:7], mark))
        if self.call(["gh", "pr", "comment", str(pr), "-R", self.repo, "--body", text]).returncode:
            raise Stop("COMMENT_NOT_CONFIRMED", "PR %d; the next run looks for it first" % pr)

    def read_back(self, record):
        """True when GitHub says that exactly the recorded commit was merged."""
        now = self.view(record["pr"])
        if now["state"] != "MERGED":
            return False
        if now["head"] != record["head"] or not now["merge"]:
            raise Stop("PR_CHANGED", "PR %d was merged with %s" % (record["pr"], now["head"]))
        self.save(record, "merged", "MERGED", merge_commit=now["merge"])
        return True

    def deliver(self, ticket, record):
        if record["pr"] and record["head"] and self.read_back(record):
            return
        self.wait_for(lambda: audits_ended(ticket), "AUDIT_TIME_LIMIT", "the two reports have not ended")
        problems = audit_problems(ticket)
        if problems:
            raise Stop("AUDIT_NOT_PASSED", "; ".join(problems))
        self.save(record, "audits")
        base = self.fetch_target(ticket)
        head = self.publish(ticket, record, base)
        self.save(record, "pushed")
        pr = record["pr"] or self.open_pr(ticket)
        self.save(record, "pull_request", pr=pr)
        self.wait_ci(pr, head)
        self.save(record, "ci")
        now = self.gate(ticket, pr, head, base)
        self.comment(ticket, pr, head)
        if now["draft"]:
            self.call(["gh", "pr", "ready", str(pr), "-R", self.repo])
        self.gate(ticket, pr, head, base)
        # From here until GitHub answers, nobody knows whether the merge happened.
        self.save(record, "merging", "UNKNOWN")
        answer = self.call(["gh", "pr", "merge", str(pr), "-R", self.repo, "--merge", "--match-head-commit", head])
        for attempt in range(TRIES):
            if self.read_back(record):
                return
            self.sleep(5)
        detail = (answer.stderr.strip().splitlines() or ["GitHub still shows the PR open"])[0]
        if answer.returncode and REFUSED.search(answer.stderr):
            self.save(record, "merging", "STOPPED")
            raise Stop("NOT_MERGED", detail)
        raise Stop("MERGE_NOT_CONFIRMED", detail + "; the next run reads GitHub first")

    def merge(self):
        previous = None
        self.state.mkdir(parents=True, exist_ok=True, mode=0o700)
        for ticket in self.tickets:
            with open(self.state / ("%d.lock" % ticket["issue"]), "a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    raise Stop("ALREADY_RUNNING", "#%d" % ticket["issue"]) from None
                record = self.open_record(ticket)
                if record.get("result") != "MERGED":
                    for issue in [*ticket["after"], *([previous] if previous else [])]:
                        self.wait_previous(issue)
                    try:
                        self.deliver(ticket, record)
                    except Stop as error:
                        if record.get("result") != "UNKNOWN":
                            self.save(record, record.get("step", "start"), "STOPPED", reason=str(error))
                        raise
            previous = ticket["issue"]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--merge", action="store_true", help="really push, open PRs and merge; the default only checks")
    parser.add_argument("--state", type=Path, default=Path(os.environ.get("KOE_MERGE_STATE", "~/.koe/delegator/merge-state")))
    parser.add_argument("--wait", type=int, default=0, help="seconds to wait for reports and for tickets in `after`")
    parser.add_argument("--ci-limit", type=int, default=7200, help="seconds to wait for CI")
    args = parser.parse_args()
    try:
        plan, problems = load_plan(json.loads(args.plan.read_text(encoding="utf-8")), args.plan.resolve().parent)
        if problems:
            raise Stop("BAD_PLAN", "\n" + "\n".join(problems))
        chain = Chain(plan, args.state.expanduser(), wait=args.wait, ci_limit=args.ci_limit)
        if args.merge:
            chain.merge()
            return 0
        rows = chain.check()
        print(json.dumps(dict(mode="check", tickets=rows), ensure_ascii=False, indent=1))
        return 1 if any(row["status"] in ("BLOCKED", "UNKNOWN") for row in rows) else 0
    except (Stop, OSError, ValueError) as error:
        print(error, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
