import json
from pathlib import Path
import subprocess
import tempfile
import unittest

import agent_session as s

QUOTA = "⚠ You've reached your Google AI Pro quota limit. Resets 5:15 PM."
BOX = QUOTA + "\n\nQuota limit reached\n> 1. Wait for the reset\n  2. Switch model\n"
EMPTY = "\n────────\n> \n────────\n  ? for shortcuts\n"


class ScreenTests(unittest.TestCase):
    def test_empty_input_is_ready_only_without_dialog_or_running_turn(self):
        self.assertTrue(s.input_ready("Welcome" + EMPTY))
        self.assertTrue(s.input_ready("Welcome\n❯ \n"))
        self.assertFalse(s.input_ready("Welcome\n> half typed\n"))
        self.assertFalse(s.input_ready("Do you want to proceed?\n> \n"))
        self.assertFalse(s.input_ready("Working (esc to interrupt)\n> \n"))

    def test_open_quota_box_is_seen_and_is_not_ready(self):
        self.assertTrue(s.quota_box(BOX))
        self.assertFalse(s.input_ready(BOX + "\n> \n"))

    def test_notice_left_after_the_box_was_closed_does_not_mean_used_up(self):
        left = QUOTA + EMPTY
        self.assertFalse(s.quota_box(left))
        self.assertTrue(s.input_ready(left))
        self.assertFalse(s.new_quota_notice(left, left))

    def test_notice_that_appeared_after_sending_is_new(self):
        self.assertTrue(s.new_quota_notice("" + EMPTY, QUOTA + EMPTY))
        later = QUOTA.replace("5:15", "9:40")
        self.assertTrue(s.new_quota_notice(QUOTA, QUOTA + "\n" + later))
        self.assertTrue(s.new_quota_notice(QUOTA, QUOTA + "\n" + QUOTA))

    def test_notice_broken_over_two_lines_is_still_found(self):
        wrapped = QUOTA.replace("Pro quota", "Pro\n  quota")
        self.assertEqual(s.quota_notices(wrapped), [" ".join(QUOTA.split())[2:]])

    def test_marker_counts_only_on_its_own_line(self):
        self.assertTrue(s.marker_line("done\n⏺ T1_COMPLETE\n", "T1_COMPLETE"))
        self.assertFalse(s.marker_line("finally print T1_COMPLETE on a line\n", "T1_COMPLETE"))
        self.assertFalse(s.marker_line("最后单独一行输出：T1_COMPLETE\n", "T1_COMPLETE"))

    def test_report_ends_only_when_the_marker_is_the_last_line(self):
        self.assertTrue(s.report_text_ended("VERDICT: PASS\nAUDIT_REPORT_END\n\n"))
        self.assertFalse(s.report_text_ended("grep AUDIT_REPORT_END\nAUDIT_REPORT_END\nmore"))
        self.assertFalse(s.report_text_ended(""))

    def test_report_marker_must_be_the_whole_last_line(self):
        for last in ("AUDIT_REPORT_END not finished", "AUDIT_REPORT_ENDING", "AUDIT_REPORT_END.", "AUDIT_REPORT_END: after the checks",
                     "`AUDIT_REPORT_END`", "- AUDIT_REPORT_END"):
            with self.subTest(last):
                self.assertFalse(s.report_text_ended("VERDICT: PASS\n" + last + "\n"))


class FakeHerdr:
    """One pane. `turn` is a list of (status, screen, effect) shown one per wait."""

    def __init__(self, turn, kind="agy", status="idle", screen=EMPTY, cwd="/old", moves=True):
        self.status, self.text, self.kind, self.cwd, self.moves = status, screen, kind, cwd, moves
        self.turn, self.prompts, self.now, self.running = list(turn), [], 0.0, False
        self.terminal = "term_a"

    def run(self, argv, **_):
        rest = argv[3:]
        if rest[:2] == ["agent", "list"]:
            row = dict(pane_id="p", agent_status=self.status, agent=self.kind, cwd=self.cwd, terminal_id=self.terminal)
            return self.ok(json.dumps(dict(result=dict(agents=[row]))))
        if rest[:2] == ["pane", "read"]:
            return self.ok(self.text)
        if rest[:2] == ["agent", "prompt"]:
            text = rest[3]
            self.prompts.append(text)
            if text in ("/clear", "/new"):
                self.running = False
                if QUOTA not in self.text:
                    self.text = EMPTY
            elif text.startswith("/cd "):
                if self.moves:
                    self.cwd = text[4:]
            else:
                self.running = True
                self.step()
            return self.ok("{}")
        raise AssertionError(argv)

    @staticmethod
    def ok(text):
        return subprocess.CompletedProcess([], 0, text, "")

    def step(self):
        if self.running and self.turn:
            self.status, self.text, effect = self.turn.pop(0)
            if effect:
                effect()

    def sleep(self, seconds):
        self.now += seconds
        self.step()

    def session(self):
        return s.Session("p", run=self.run, clock=lambda: self.now, sleep=self.sleep)


class QueueTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.items = []
        for name in ("A", "B"):
            brief = self.root / (name + "-brief.md")
            brief.write_text("review\nAUDIT_REPORT_END\n")
            self.items.append((brief, self.root / (name + ".md")))

    def write(self, index):
        return lambda: self.items[index][1].write_text("VERDICT: PASS\nAUDIT_REPORT_END\n")

    def stop(self, code, herdr, **limits):
        with self.assertRaises(s.Stop) as caught:
            s.audit(herdr.session(), self.items, report=lambda *_: None, **limits)
        self.assertEqual(caught.exception.code, code)
        return caught.exception

    def test_two_items_are_cleared_and_sent_one_at_a_time(self):
        herdr = FakeHerdr([("working", "x", None), ("working", "x", self.write(0)), ("idle", EMPTY, None),
                           ("working", "x", None), ("idle", EMPTY, self.write(1))])
        s.audit(herdr.session(), self.items, report=lambda *_: None)
        self.assertEqual([p if p[0] == "/" else "brief" for p in herdr.prompts],
                         ["/clear", "brief", "/clear", "brief"])

    def test_report_alone_is_not_enough_while_the_agent_still_works(self):
        herdr = FakeHerdr([("working", EMPTY, self.write(0))])
        error = self.stop("TIME_LIMIT", herdr, limit=300)
        self.assertEqual(len(herdr.prompts), 2)
        self.assertIn("A-brief.md", str(error))
        self.assertLessEqual(herdr.now, 330)

    def test_used_up_quota_stops_the_queue_at_once_and_answers_nothing(self):
        for status in ("idle", "blocked"):
            with self.subTest(status):
                herdr = FakeHerdr([("working", "x", None), (status, BOX, None)])
                self.stop("QUOTA_USED_UP", herdr)
                self.assertLess(herdr.now, 60)
                self.assertEqual(len(herdr.prompts), 2)

    def test_quota_notice_without_a_box_also_stops_at_once(self):
        herdr = FakeHerdr([("working", "x", None), ("idle", QUOTA + EMPTY, None)])
        self.stop("QUOTA_USED_UP", herdr)
        self.assertLess(herdr.now, 60)

    def test_quota_box_is_reported_even_if_the_status_still_says_working(self):
        herdr = FakeHerdr([("working", "x", None), ("working", BOX, None)])
        self.stop("QUOTA_USED_UP", herdr)
        self.assertLess(herdr.now, 90)

    def test_box_already_open_is_reported_without_waiting_or_sending(self):
        herdr = FakeHerdr([], screen=BOX)
        self.stop("QUOTA_USED_UP", herdr)
        self.assertEqual((herdr.now, herdr.prompts), (0.0, []))

    def test_old_notice_does_not_keep_a_usable_agent_from_working(self):
        shown = QUOTA + EMPTY
        herdr = FakeHerdr([("working", shown, None), ("idle", shown, self.write(0)),
                           ("working", shown, None), ("idle", shown, self.write(1))], screen=shown)
        s.audit(herdr.session(), self.items, report=lambda *_: None)
        self.assertEqual(len(herdr.prompts), 4)

    def test_stop_with_only_an_old_notice_says_the_cause_is_not_known(self):
        shown = QUOTA + EMPTY
        herdr = FakeHerdr([("working", shown, None), ("idle", shown, None)], screen=shown)
        error = self.stop("STOPPED_WITHOUT_END", herdr)
        self.assertIn("before this task", str(error))

    def test_unknown_box_stops_soon_whatever_its_text_says(self):
        # Made-up texts: no real Claude box was recorded, so nothing here may depend on the words.
        for shown in ("You've hit your limit\n\nWhat do you want to do?\n❯ 1. Wait\n  2. Upgrade\n",
                      "Something new\n> Option A\n  Option B\nEnter to choose\n"):
            with self.subTest(shown):
                herdr = FakeHerdr([("working", "x", None), ("idle", shown, None)])
                error = self.stop("STOPPED_WITHOUT_END", herdr)
                self.assertLess(herdr.now, 120)
                self.assertEqual(len(herdr.prompts), 2)
                self.assertIn(shown.strip(), str(error))

    def test_countdown_in_an_unknown_box_is_not_progress(self):
        turn = [("idle", "Limit. Try again in %d s\n❯ 1. Wait\n" % n, None) for n in range(500, 0, -1)]
        herdr = FakeHerdr([("working", "x", None), *turn])
        self.stop("STOPPED_WITHOUT_END", herdr)
        self.assertLess(herdr.now, 120)

    def test_changing_screen_or_working_agent_is_not_stopped_early(self):
        words = [("idle", "line " + "a" * n, None) for n in range(20)]
        herdr = FakeHerdr([("working", "x", None), *words, *[("working", "still", None)] * 20, ("idle", EMPTY, self.write(0)),
                           ("working", "x", None), ("idle", EMPTY, self.write(1))])
        s.audit(herdr.session(), self.items, report=lambda *_: None)
        self.assertEqual(len(herdr.prompts), 4)

    def test_turn_that_ended_with_a_background_command_running_is_waited_for(self):
        shown = "✻ Cooked for 11m 15s · done 2:47 AM · 1 shell still running\n" + EMPTY
        herdr = FakeHerdr([("working", "x", None), *[("idle", shown, None)] * 40, ("working", "x", None), ("idle", EMPTY, self.write(0)),
                           ("working", "x", None), ("idle", EMPTY, self.write(1))])
        try:
            s.audit(herdr.session(), self.items, report=lambda *_: None)
        except s.Stop as error:
            self.fail("the running command was not waited for: %s" % error)
        self.assertEqual(len(herdr.prompts), 4)
        # The line of an earlier turn says nothing about the last one.
        herdr = FakeHerdr([("working", "x", None), ("idle", shown.replace(EMPTY, "✻ Cooked for 1m\n" + EMPTY), None)])
        self.items = [(Path(str(a) + "2"), Path(str(b) + "2")) for a, b in self.items]
        for brief, report in self.items:
            brief.write_text("write %s and %s" % (report, s.END), encoding="utf-8")
        self.stop("STOPPED_WITHOUT_END", herdr)

    BACKGROUND = "✻ Cooked for 11m 15s · done 2:47 AM · 1 shell still running\n" + EMPTY

    def test_written_report_does_not_end_the_turn_while_a_background_command_runs(self):
        herdr = FakeHerdr([("working", "x", None), ("idle", self.BACKGROUND, self.write(0)), *[("idle", self.BACKGROUND, None)] * 40,
                           ("working", "x", lambda: seen.append(len(herdr.prompts))), ("idle", EMPTY, None),
                           ("working", "x", None), ("idle", EMPTY, self.write(1))])
        seen = []
        try:
            s.audit(herdr.session(), self.items, report=lambda *_: None)
        except s.Stop as error:
            self.fail("the next item was started beside the running command: %s" % error)
        self.assertEqual((seen, len(herdr.prompts)), ([2], 4), "the next item was started beside the running command")

    def test_last_report_is_not_called_finished_while_a_background_command_runs(self):
        self.items = self.items[:1]
        herdr = FakeHerdr([("working", "x", None), ("idle", self.BACKGROUND, self.write(0))])
        self.stop("TIME_LIMIT", herdr, limit=600)

    def test_session_with_a_background_command_is_not_cleared(self):
        herdr = FakeHerdr([], screen=self.BACKGROUND)
        self.stop("NOT_READY", herdr, ready_limit=60)
        self.assertEqual(herdr.prompts, [])

    def test_written_report_does_not_hide_an_open_box(self):
        self.items = self.items[:1]
        herdr = FakeHerdr([("working", "x", None), ("idle", "Something new\n> Option A\n  Option B\n", self.write(0))])
        self.assertIn("the result is written", str(self.stop("STOPPED_WITHOUT_END", herdr)))

    def test_dialog_is_left_for_the_user(self):
        herdr = FakeHerdr([("working", "x", None), ("blocked", "Do you want to run it?", None)])
        self.stop("NEEDS_USER", herdr)
        self.assertEqual(len(herdr.prompts), 2)

    def test_busy_agent_is_never_cleared(self):
        herdr = FakeHerdr([], status="working", screen="typing")
        self.stop("NOT_READY", herdr, ready_limit=60)
        self.assertEqual(herdr.prompts, [])

    def test_existing_report_and_wrong_brief_are_found_before_anything_is_sent(self):
        self.items[1][1].write_text("old")
        self.items[0][0].write_text("no end marker")
        herdr = FakeHerdr([])
        error = self.stop("BAD_INPUT", herdr)
        self.assertIn("A-brief.md", str(error))
        self.assertIn("B.md", str(error))
        self.assertEqual(herdr.prompts, [])

    def test_another_terminal_in_the_same_pane_is_noticed(self):
        herdr = FakeHerdr([("working", "x", None)])
        session = herdr.session()
        session.agent()
        herdr.terminal = "term_b"
        with self.assertRaises(s.Stop) as caught:
            session.agent()
        self.assertEqual(caught.exception.code, "AGENT_CHANGED")

    def test_lost_herdr_is_not_reported_as_a_missing_agent(self):
        def broken(argv, **_):
            return subprocess.CompletedProcess(argv, 1, "", "no socket")
        with self.assertRaises(s.Stop) as caught:
            s.Session("p", run=broken, clock=lambda: 0, sleep=lambda _: None).agent()
        self.assertEqual(caught.exception.code, "HERDR_UNAVAILABLE")


class ImplementTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.brief, self.handoff = self.root / "brief.md", self.root / "handoff.md"
        self.brief.write_text("last line: T1_COMPLETE\n")

    def go(self, herdr):
        return s.implement(herdr.session(), self.root, self.brief, self.handoff, "T1_COMPLETE", report=lambda *_: None)

    def finish(self):
        self.handoff.write_text("done")

    def test_moves_to_the_worktree_and_waits_for_handoff_and_marker(self):
        herdr = FakeHerdr([("working", "x", None), ("idle", "⏺ T1_COMPLETE" + EMPTY, self.finish)], kind="claude")
        self.go(herdr)
        self.assertEqual(herdr.prompts[:2], ["/clear", "/cd " + str(self.root)])

    def test_written_handoff_does_not_finish_while_a_background_command_runs(self):
        shown = "⏺ T1_COMPLETE\n✻ Cooked for 3m · 1 shell still running\n" + EMPTY
        times = []
        herdr = FakeHerdr([("working", "x", None), ("idle", shown, self.finish), *[("idle", shown, None)] * 20,
                           ("working", "x", lambda: times.append(herdr.now)), ("idle", "⏺ T1_COMPLETE\n✻ Cooked for 1m\n" + EMPTY, None)], kind="claude")
        self.go(herdr)
        self.assertTrue(times, "the running command was not waited for")

    def test_marker_mentioned_in_text_does_not_finish(self):
        text = "I will print T1_COMPLETE at the end" + EMPTY
        herdr = FakeHerdr([("working", "x", None), ("idle", text, self.finish)])
        with self.assertRaises(s.Stop) as caught:
            self.go(herdr)
        self.assertEqual(caught.exception.code, "STOPPED_WITHOUT_END")

    def test_brief_is_not_sent_from_the_wrong_directory(self):
        herdr = FakeHerdr([], moves=False)
        with self.assertRaises(s.Stop) as caught:
            self.go(herdr)
        self.assertEqual(caught.exception.code, "WRONG_DIRECTORY")
        self.assertEqual(len(herdr.prompts), 2)


if __name__ == "__main__":
    unittest.main()
