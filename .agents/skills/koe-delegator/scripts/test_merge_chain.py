import json
from pathlib import Path
import subprocess
import tempfile
import unittest

import merge_chain as m


def done(text="", code=0, error=""):
    return subprocess.CompletedProcess([], code, text, error)


class Hub:
    """GitHub stand-in on top of a local bare repository. git itself runs for real, offline."""

    def __init__(self, root):
        self.root, self.origin, self.prs, self.writes = root, root / "origin.git", {}, []
        self.checks = [dict(name=name, bucket="pass") for name in (*m.FINAL_CHECKS, *("c%d" % n for n in range(8)))]
        self.broken, self.closing, self.lose_merge_reply, self.merge_error = set(), [], False, None

    def ref(self, name):
        found = subprocess.run(["git", "-C", str(self.origin), "rev-parse", "-q", "--verify", "refs/heads/" + name],
                               capture_output=True, text=True, check=False)
        return found.stdout.strip()

    def view(self, number):
        pr = self.prs[number]
        return dict(number=number, title=pr["title"], body=pr["body"], state=pr["state"], isDraft=pr["draft"], baseRefName="master",
                    headRefOid=pr.get("merged_head") or self.ref(pr["branch"]), closingIssuesReferences=self.closing,
                    mergeCommit=pr.get("merge"), comments=pr["comments"])

    def run(self, argv, **_):
        if argv[0] == "git":
            return subprocess.run(argv, capture_output=True, text=True, check=False)
        words = argv[1:]
        name = " ".join(words[:2]) if words[0] != "api" else "api"
        if name in self.broken:
            return done(code=1, error="could not connect")
        if name == "api":
            return done(json.dumps(dict(commit=dict(sha=self.ref("master")))))
        if name == "pr list":
            branch = words[words.index("--head") + 1]
            return done(json.dumps([dict(number=n) for n, p in self.prs.items() if p["branch"] == branch and p["state"] == "OPEN"]))
        if name == "pr view":
            return done(json.dumps(self.view(int(words[2]))))
        if name == "pr checks":
            if not self.checks:
                return done(code=1, error="no checks reported on the 'x' branch")
            code = 8 if any(c["bucket"] == "pending" for c in self.checks) else 0
            return done(json.dumps(self.checks), code)
        self.writes.append(name)
        if name == "pr create":
            number = 100 + len(self.prs)
            self.prs[number] = dict(branch=words[words.index("--head") + 1], state="OPEN", draft=False, comments=[],
                                    title=words[words.index("--title") + 1], body=Path(words[words.index("--body-file") + 1]).read_text())
            return done("https://example.invalid/pull/%d\n" % number)
        pr = self.prs[int(words[2])]
        if name == "pr comment":
            pr["comments"].append(dict(body=words[words.index("--body") + 1]))
        elif name == "pr ready":
            pr["draft"] = False
        elif name == "pr merge":
            if words[words.index("--match-head-commit") + 1] != self.ref(pr["branch"]):
                return done(code=1, error="head changed")
            if self.merge_error:
                return done(code=1, error=self.merge_error)
            pr["merged_head"] = self.ref(pr["branch"])
            self.merge(pr)
            if self.lose_merge_reply:
                self.broken.add("pr view")
                return done(code=1, error="timeout")
        return done()

    def merge(self, pr):
        work = self.root / "merger"
        if not work.exists():
            clone(self.origin, work)
        command(work, "fetch", "-q", "origin")
        command(work, "checkout", "-q", "-B", "master", "origin/master")
        command(work, "merge", "-q", "--no-ff", "-m", "merge", "origin/" + pr["branch"])
        command(work, "push", "-q", "origin", "master")
        pr.update(state="MERGED", merge=dict(oid=self.ref("master")))


def command(path, *args):
    return subprocess.run(["git", "-C", str(path), *args], check=True, capture_output=True, text=True).stdout.strip()


def clone(origin, path):
    subprocess.run(["git", "clone", "-q", str(origin), str(path)], check=True, capture_output=True)
    for key, value in (("user.name", "t"), ("user.email", "t@example.invalid"), ("commit.gpgsign", "false")):
        command(path, "config", key, value)


class ChainTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        subprocess.run(["git", "init", "-q", "--bare", "-b", "master", str(self.root / "origin.git")], check=True)
        seed = self.root / "seed"
        clone(self.root / "origin.git", seed)
        self.commit(seed, "base.txt")
        command(seed, "push", "-q", "origin", "HEAD:master")
        self.seed, self.hub, self.now = seed, Hub(self.root), 0
        # A stack: #73 sits on #71.
        self.tickets = [self.ticket(71, None), None]
        self.tickets[1] = self.ticket(73, self.tickets[0]["audited"])
        self.state = self.root / "state"
        self.effects = []

    def commit(self, path, name):
        (path / name).write_text(name)
        command(path, "add", name)
        command(path, "commit", "-qm", name)
        return command(path, "rev-parse", "HEAD")

    def ticket(self, issue, below):
        work = self.root / ("w%d" % issue)
        clone(self.root / "origin.git", work)
        if below:
            command(work, "fetch", "-q", str(self.root / "w71"), "task/71")
            command(work, "checkout", "-q", "-b", "task/%d" % issue, below)
        else:
            command(work, "checkout", "-q", "-b", "task/%d" % issue)
        audited = self.commit(work, "t%d.txt" % issue)
        body = self.root / ("body%d.md" % issue)
        body.write_text("Refs #%d" % issue)
        value = dict(issue=issue, worktree=str(work), branch="task/%d" % issue, audited=audited,
                     opus=str(self.root / ("opus%d.md" % issue)), agy=str(self.root / ("agy%d.md" % issue)),
                     pr=None, title="T%d" % issue, body_file=str(body), registered=True)
        self.report(value, "opus")
        self.report(value, "agy")
        return value

    def report(self, ticket, who, verdict="PASS", commit=None, end="AUDIT_REPORT_END"):
        Path(ticket[who]).write_text("VERDICT: %s\n%s\n- base：`%s`\n- head：`%s`（已核对，工作树干净）\n%s\n" % (
            verdict, who, "d" * 40, commit or ticket["audited"], end))

    def sleep(self, seconds):
        self.now += seconds
        if self.effects:
            self.effects.pop(0)()

    def chain(self, *tickets, wait=0):
        plan, problems = m.load_plan(dict(repo="anzchy/koe", target="master", tickets=list(tickets or self.tickets)), self.root)
        self.assertEqual(problems, [])
        return m.Chain(plan, self.state, run=self.hub.run, clock=lambda: self.now, sleep=self.sleep, report=lambda *_: None,
                       wait=wait, ci_limit=600)

    def record(self, issue):
        return json.loads((self.state / ("%d.json" % issue)).read_text())

    def stops(self, code, *tickets, **options):
        with self.assertRaises(m.Stop) as caught:
            self.chain(*tickets, **options).merge()
        self.assertEqual(caught.exception.code, code, str(caught.exception))
        self.assertNotIn("pr merge", self.hub.writes)
        return caught.exception

    # Checking only

    def test_default_mode_changes_nothing(self):
        before = command(self.root / "w71", "rev-parse", "HEAD")
        rows = self.chain().check()
        self.assertEqual([row["status"] for row in rows], ["CAN_START", "CAN_START"])
        self.assertEqual((self.hub.writes, self.state.exists(), self.hub.ref("task/71")), ([], False, ""))
        self.assertEqual(command(self.root / "w71", "rev-parse", "HEAD"), before)

    def test_check_lists_every_problem_of_every_ticket(self):
        self.report(self.tickets[0], "agy", verdict="CHANGES")
        (self.root / "w71/t71.txt").write_text("unsaved")
        self.report(self.tickets[1], "opus", commit="0" * 40)
        rows = self.chain().check()
        self.assertEqual([row["status"] for row in rows], ["BLOCKED", "BLOCKED"])
        self.assertEqual(len(rows[0]["problems"]), 2)

    def test_check_tells_a_failed_query_from_no_pull_request(self):
        self.hub.broken = {"pr list"}
        self.assertEqual(self.chain(self.tickets[0]).check()[0]["status"], "UNKNOWN")

    # Merging

    def test_stack_is_merged_in_order_and_recorded(self):
        self.chain().merge()
        for ticket in self.tickets:
            record = self.record(ticket["issue"])
            self.assertEqual((record["result"], record["audited"]), ("MERGED", ticket["audited"]))
            self.assertTrue(record["pr"] and record["head"] and record["base"] and record["merge_commit"] and record["at"])
        self.assertEqual(self.record(73)["merge_commit"], self.hub.ref("master"))
        self.assertEqual(self.hub.writes.count("pr merge"), 2)

    def test_second_run_repeats_no_external_write(self):
        self.chain().merge()
        writes = list(self.hub.writes)
        self.chain().merge()
        self.assertEqual(self.hub.writes, writes)

    def test_both_reports_must_pass_name_the_commit_end_and_differ(self):
        ticket = self.tickets[0]
        for change in (dict(verdict="CHANGES"), dict(commit="0" * 40), dict(verdict="PASS maybe")):
            with self.subTest(change):
                self.report(ticket, "agy", **change)
                self.stops("AUDIT_NOT_PASSED", ticket)
        self.report(ticket, "agy", end="AUDIT_REPORT_END is the marker I will print")
        Path(ticket["agy"]).write_text(Path(ticket["agy"]).read_text() + "still writing\n")
        self.stops("AUDIT_TIME_LIMIT", ticket)
        Path(ticket["agy"]).write_text(Path(ticket["opus"]).read_text())
        self.stops("AUDIT_NOT_PASSED", ticket)

    def test_reports_without_the_exact_end_line_are_refused(self):
        ticket = self.tickets[0]
        for end in ("AUDIT_REPORT_END not finished", "AUDIT_REPORT_ENDING", "AUDIT_REPORT_END: after the last check"):
            with self.subTest(end):
                for who in ("opus", "agy"):
                    self.report(ticket, who, end=end)
                read = {key: Path(ticket[key]) for key in ("opus", "agy")}
                self.assertEqual(m.audit_problems(dict(ticket, **read)), ["opus report has not ended", "agy report has not ended"])
                self.stops("AUDIT_TIME_LIMIT", ticket)

    def test_report_about_another_commit_is_refused_even_if_it_names_this_one(self):
        ticket, other = self.tickets[0], "b" * 40
        for lines in ("- base：`%s`\n- head：`%s`" % (ticket["audited"], other),
                      "- **base**：`%s`\n- **head**：`%s`，base 是 `%s`" % (ticket["audited"], other, ticket["audited"]),
                      "- base：`%s`" % ticket["audited"], "the head is %s" % ticket["audited"],
                      "- Base/HEAD：`%s`" % ticket["audited"], "- head：`%s`" % ticket["audited"][:12],
                      "- head：`%s`\n- head：`%s`" % (ticket["audited"], other)):
            with self.subTest(lines):
                Path(ticket["agy"]).write_text("VERDICT: PASS\n%s\nAUDIT_REPORT_END\n" % lines)
                self.stops("AUDIT_NOT_PASSED", ticket)
        self.assertEqual(self.hub.writes, [])

    def test_both_ways_the_auditors_write_the_head_line_are_read(self):
        commit = "a" * 40
        for line in ("- head：`%s`", "- **head**：`%s`（已核对，与工作树 HEAD 一致）", "- head：`%s`，base：`" + "b" * 40 + "`",
                     "- **head：** `%s`", "HEAD: %s"):
            with self.subTest(line):
                self.assertEqual(m.HEAD.findall("- base：`%s`\n%s\n" % ("b" * 40, line % commit)), [commit])

    def test_waiting_for_audits_ends_when_both_are_written(self):
        text = Path(self.tickets[0]["agy"]).read_text()
        Path(self.tickets[0]["agy"]).unlink()
        self.effects = [lambda: None, lambda: Path(self.tickets[0]["agy"]).write_text(text)]
        self.chain(self.tickets[0], wait=600).merge()
        self.assertEqual(self.record(71)["result"], "MERGED")

    def test_marker_in_a_log_does_not_start_the_next_ticket(self):
        ticket = dict(self.tickets[1], after=[71])
        self.state.mkdir()
        (self.state / "chain.log").write_text("ALL71_DONE\nMERGED\n")
        self.stops("PREVIOUS_TIME_LIMIT", ticket, wait=60)
        (self.state / "71.json").write_text(json.dumps(dict(schema=1, issue=71, repo="anzchy/koe", result="WORKING", note="MERGED")))
        self.stops("PREVIOUS_TIME_LIMIT", ticket, wait=60)
        self.assertEqual(self.hub.writes, [])

    def test_next_ticket_stops_when_the_previous_one_stopped(self):
        self.report(self.tickets[0], "agy", verdict="CHANGES")
        self.stops("AUDIT_NOT_PASSED")
        self.assertEqual(self.record(71)["result"], "STOPPED")
        now = self.now
        self.stops("PREVIOUS_STOPPED", dict(self.tickets[1], after=[71]), wait=6000)
        self.assertEqual(self.now, now)

    def test_ci_must_be_complete_and_green(self):
        good = self.hub.checks
        for checks, code in ((good[:9], "CI_TIME_LIMIT"), ([], "CI_TIME_LIMIT"),
                             (good[:9] + [dict(name="x", bucket="fail")], "CI_FAILED"),
                             (good[:9] + [dict(name="x", bucket="cancel")], "CI_FAILED"),
                             (good[:9] + [dict(name="x", bucket="pending")], "CI_TIME_LIMIT"),
                             (good[1:] + [dict(name="x", bucket="pass")], "CI_TIME_LIMIT"),
                             (good[:1] + good[2:] + [dict(name="x", bucket="pass")], "CI_TIME_LIMIT"),
                             (good + [dict(name="x", bucket="skipping")], "CI_NOT_GREEN")):
            with self.subTest(code=code, count=len(checks)):
                self.hub.checks = checks
                self.stops(code, self.tickets[0])

    def test_unreachable_ci_is_not_called_missing_ci(self):
        self.hub.broken = {"pr checks"}
        self.stops("QUERY_FAILED", self.tickets[0])

    def test_pull_request_that_closes_an_issue_is_refused(self):
        self.hub.closing = [dict(number=71)]
        self.stops("PR_CHANGED", self.tickets[0])

    def test_final_checks_are_also_required_at_the_moment_of_merging(self):
        original = m.Chain.wait_ci

        def late(chain, *args):
            original(chain, *args)
            self.hub.checks = self.hub.checks[1:] + [dict(name="x", bucket="pass")]
        m.Chain.wait_ci = late
        self.addCleanup(setattr, m.Chain, "wait_ci", original)
        self.assertIn("P1 final status=missing", str(self.stops("CI_NOT_GREEN", self.tickets[0])))

    def test_final_check_that_appears_late_is_waited_for(self):
        good = self.hub.checks
        self.hub.checks = good[1:] + [dict(name="x", bucket="pass")]
        self.effects = [lambda: None, lambda: setattr(self.hub, "checks", good)]
        try:
            self.chain(self.tickets[0]).merge()
        except m.Stop as error:
            self.fail("stopped instead of waiting: %s" % error)
        self.assertEqual(self.record(71)["result"], "MERGED")

    def test_closing_words_are_found_and_plain_references_are_not(self):
        for text in ("Fixes #71", "closes: #71", "Resolved GH-71", "fix gh-71", "close anzchy/koe#71",
                     "修复Closes #71", "Fixes https://github.com/anzchy/koe/issues/71", "fixed\n#71"):
            with self.subTest(text):
                self.assertTrue(m.CLOSES.search(text))
        for text in ("连接录音卡并把密钥存入钥匙串（#67）", "fix(store): recover a refused hot retry (#76)", "Refs #99", "Refs GH-99",
                     "Merge pull request #100 from anzchy/task/95-wifi-checks", "prefixes #7", "fix the list (#68)"):
            with self.subTest(text):
                self.assertFalse(m.CLOSES.search(text))

    def message(self, text):
        """Another audited commit on #71 with this message."""
        work, ticket = self.root / "w71", self.tickets[0]
        command(work, "commit", "-q", "--allow-empty", "-m", text)
        command(work, "commit", "-q", "--allow-empty", "-m", "later (#71)")
        ticket["audited"] = command(work, "rev-parse", "HEAD")
        self.report(ticket, "opus")
        self.report(ticket, "agy")
        return ticket

    def test_commit_message_that_closes_an_issue_is_refused(self):
        ticket = self.message("work\n\nFixes GH-71")
        row = self.chain(ticket).check()[0]
        self.assertEqual(row["status"], "BLOCKED")
        self.assertIn("COMMIT_CLOSES_ISSUE", row["problems"][0])
        self.stops("COMMIT_CLOSES_ISSUE", ticket)
        self.assertEqual((self.hub.writes, self.hub.ref("task/71")), ([], ""))

    def test_commit_messages_are_read_again_at_the_moment_of_merging(self):
        ticket = self.message("Fixes #71")
        original = m.Chain.refuse_closing
        seen = []

        def second(chain, *args):
            seen.append(args)
            if len(seen) > 1:
                original(chain, *args)
        m.Chain.refuse_closing = second
        self.addCleanup(setattr, m.Chain, "refuse_closing", original)
        self.stops("COMMIT_CLOSES_ISSUE", ticket)

    def test_closing_message_already_on_master_is_not_this_tickets_problem(self):
        command(self.seed, "commit", "-q", "--allow-empty", "-m", "Fixes #5")
        command(self.seed, "push", "-q", "origin", "HEAD:master")
        self.chain(self.tickets[0]).merge()
        self.assertEqual(self.record(71)["result"], "MERGED")

    def test_title_and_body_of_an_existing_pull_request_are_read(self):
        ticket = self.tickets[0]
        command(self.root / "w71", "push", "-q", "origin", "task/71")
        for change in (dict(title="Fixes #71"), dict(body="done\n\nCloses GH-71")):
            with self.subTest(change):
                self.hub.prs[100] = dict(dict(branch="task/71", state="OPEN", draft=False, comments=[], title="T", body="Refs #71"), **change)
                self.assertIn("the PR closes an issue", self.chain(dict(ticket, pr=100)).check()[0]["problems"])
                self.stops("PR_CHANGED", dict(ticket, pr=100))

    def test_trailer_that_closes_an_issue_is_refused(self):
        for trailer, text in (("Closes #71", "would close"), ("Fixes GH-71", "would close"), (7, "must be text")):
            with self.subTest(trailer):
                plan = dict(repo="anzchy/koe", target="master", tickets=[dict(self.tickets[0], trailer=trailer)])
                self.assertIn(text, "\n".join(m.load_plan(plan, self.root)[1]))

    def test_files_that_differ_from_the_audited_commit_are_refused(self):
        self.commit(self.seed, "someone-else.txt")
        command(self.seed, "push", "-q", "origin", "HEAD:master")
        self.stops("FILES_DIFFER", self.tickets[0])
        self.assertEqual(self.hub.writes, [])

    def test_moved_master_is_refused(self):
        original = m.Chain.wait_ci

        def moved(chain, *args):
            original(chain, *args)
            self.commit(self.seed, "late.txt")
            command(self.seed, "push", "-q", "origin", "HEAD:master")
        m.Chain.wait_ci = moved
        self.addCleanup(setattr, m.Chain, "wait_ci", original)
        self.stops("MASTER_MOVED", self.tickets[0])

    def test_unsaved_or_unaudited_work_is_never_overwritten(self):
        work = self.root / "w71"
        (work / "t71.txt").write_text("unsaved")
        self.stops("WORKTREE_NOT_CLEAN", self.tickets[0])
        command(work, "checkout", "-q", "--", ".")
        extra = self.commit(work, "extra.txt")
        self.stops("BRANCH_HAS_OTHER_COMMITS", self.tickets[0])
        self.assertEqual(command(work, "rev-parse", "HEAD"), extra)

    def test_remote_branch_with_other_commits_is_refused(self):
        command(self.seed, "checkout", "-q", "-b", "other")
        self.commit(self.seed, "other.txt")
        command(self.seed, "push", "-q", "origin", "HEAD:task/71")
        self.stops("BRANCH_HAS_OTHER_COMMITS", self.tickets[0])

    def test_lost_merge_reply_is_unknown_and_then_read_back(self):
        self.hub.lose_merge_reply = True
        with self.assertRaises(m.Stop) as caught:
            self.chain(self.tickets[0]).merge()
        self.assertEqual(caught.exception.code, "QUERY_FAILED")
        self.assertEqual(self.record(71)["result"], "UNKNOWN")
        self.hub.broken, self.hub.lose_merge_reply = set(), False
        self.chain(self.tickets[0]).merge()
        self.assertEqual(self.record(71)["result"], "MERGED")
        self.assertEqual(self.hub.writes.count("pr merge"), 1)

    def test_failed_merge_command_is_unknown_until_github_is_read_again(self):
        self.hub.merge_error = "error connecting to api.github.com"
        with self.assertRaises(m.Stop) as caught:
            self.chain(self.tickets[0]).merge()
        self.assertEqual((caught.exception.code, self.record(71)["result"]), ("MERGE_NOT_CONFIRMED", "UNKNOWN"))
        self.hub.merge(self.hub.prs[100])  # GitHub finished it later.
        self.hub.prs[100]["merged_head"] = self.record(71)["head"]
        self.chain(self.tickets[0]).merge()
        self.assertEqual((self.record(71)["result"], self.hub.writes.count("pr merge")), ("MERGED", 1))

    def test_merge_that_github_refused_is_stopped(self):
        self.hub.merge_error = "GraphQL: Head branch was modified. Review and try the merge again. (mergePullRequest)"
        with self.assertRaises(m.Stop) as caught:
            self.chain(self.tickets[0]).merge()
        self.assertEqual((caught.exception.code, self.record(71)["result"]), ("NOT_MERGED", "STOPPED"))

    def test_run_after_a_ci_failure_continues_with_the_same_pull_request(self):
        good, self.hub.checks = self.hub.checks, [dict(name="x", bucket="fail")]
        self.stops("CI_FAILED", self.tickets[0])
        head = self.record(71)["head"]
        self.hub.checks = good
        self.chain(self.tickets[0]).merge()
        self.assertEqual((self.record(71)["head"], self.hub.writes.count("pr create")), (head, 1))

    def test_new_audited_commit_starts_a_new_record(self):
        self.hub.checks = [dict(name="x", bucket="fail")]
        self.stops("CI_FAILED", self.tickets[0])
        old = self.tickets[0]["audited"]
        self.tickets[0]["audited"] = self.commit(self.root / "w71", "fix.txt")
        self.report(self.tickets[0], "opus")
        self.report(self.tickets[0], "agy")
        self.stops("CI_FAILED", self.tickets[0])
        self.assertEqual(self.record(71)["audited"], self.tickets[0]["audited"])
        self.assertEqual(len(list(self.state.glob("71-%s*.json" % old[:12]))), 1)

    def test_plan_problems_are_listed_together(self):
        Path(self.tickets[0]["body_file"]).write_text("Closes #71")
        bad = [dict(self.tickets[0], audited="abc"), dict(self.tickets[1], registered=False, title=None)]
        problems = "\n".join(m.load_plan(dict(repo="anzchy/koe", target="master", tickets=bad), self.root)[1])
        for text in ("#71: audited", "#71: the PR text would close", "#73: registered", "#73: title"):
            self.assertIn(text, problems)


if __name__ == "__main__":
    unittest.main()
