import contextlib
import io
import copy
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("listener", Path(__file__).with_name("listen.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
THREAD = "00000000-0000-4000-8000-000000000001"
CONFIG = dict(schema=1, event="16-A-r1", task="KOE-16-R1-A", session="koe",
              pane="w2:p1", terminal="term_one", cwd="/tmp",
              thread=THREAD, marker="KOE-16-R1-A-DONE",
              adopt_completed=False, interval=1, grace=2,
              baseline_completion=5, expires=100)


def agent(state="done", seq=6, **kwargs):
    return dict(agent_status=state, completion_seq=seq, pane_id="w2:p1",
                terminal_id="term_one", foreground_cwd="/tmp", **kwargs)


class Listener(unittest.TestCase):
    def test_ack_and_resume_remain_acknowledged(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"config.json", CONFIG)
            m.atomic(d/"receipt.json", {"thread": THREAD})
            m.atomic(d/"status.json", {"state": "queued"})
            with contextlib.redirect_stdout(io.StringIO()):
                m.acknowledge(d, THREAD)
            self.assertEqual(m.launch(d), "acknowledged")

    def test_wrong_thread_cannot_ack(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"config.json", CONFIG)
            m.atomic(d/"receipt.json", {"thread": THREAD})
            m.atomic(d/"status.json", {"state": "queued"})
            with self.assertRaises(ValueError):
                m.acknowledge(d, "00000000-0000-4000-8000-000000000002")

    def test_working_never_ready(self):
        r = {}
        self.assertIsNone(m.observe(CONFIG, agent("working"), True, 1, r))
        self.assertTrue(r["seen_working"])

    def test_old_completion_is_not_reused(self):
        self.assertIsNone(m.observe(CONFIG, agent(seq=5), True, 1, {}))

    def test_fresh_marker_is_ready(self):
        self.assertEqual(m.observe(CONFIG, agent(), True, 1, {}), "report_ready")

    def test_explicit_adoption(self):
        c = dict(CONFIG, adopt_completed=True)
        self.assertEqual(m.observe(c, agent(seq=5), True, 1, {}), "report_ready")

    def test_missing_marker_gets_grace_then_attention(self):
        r = {}
        self.assertIsNone(m.observe(CONFIG, agent(), False, 1, r))
        self.assertEqual(m.observe(CONFIG, agent(), False, 3, r), "idle_without_report")

    def test_busy_resets_grace(self):
        r = {"settled_since": 1}
        self.assertIsNone(m.observe(CONFIG, agent("working"), False, 99, r))
        self.assertNotIn("settled_since", r)

    def test_blocked_never_autoapproves(self):
        self.assertEqual(m.observe(CONFIG, agent("blocked"), False, 1, {}), "blocked")

    def test_unknown_not_done(self):
        self.assertIsNone(m.observe(CONFIG, agent("unknown"), True, 1, {}))

    def test_names_can_change_but_terminal_cannot(self):
        with patch.object(m, "herdr", return_value={"agent": agent(name="renamed")}):
            self.assertEqual(m.source(CONFIG)["name"], "renamed")
        for field, value in (("terminal_id", "term_replacement"), ("pane_id", "w9:p9"),
                             ("foreground_cwd", "/other-repo")):
            a = agent()
            a[field] = value
            with patch.object(m, "herdr", return_value={"agent": a}), self.assertRaises(ValueError):
                m.source(CONFIG)

    def test_branch_drift_stops(self):
        c = dict(CONFIG, branch="task/16-a")
        with patch.object(m, "herdr", return_value={"agent": agent()}):
            with patch.object(m, "invoke", return_value=subprocess.CompletedProcess([], 0, "other\n", "")), self.assertRaises(m.SourceIdentityError):
                m.source(c)
            with patch.object(m, "invoke", return_value=subprocess.CompletedProcess([], 0, "task/16-a\n", "")):
                self.assertEqual(m.source(c)["pane_id"], c["pane"])

    def test_launch_after_interrupted_send_cannot_resend(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"status.json", {"state": "sending"})
            m.atomic(d/"result.json", {"result": "report_ready"})
            with patch.object(m.subprocess, "Popen") as never:
                self.assertEqual(m.launch(d), "delivery_uncertain")
                never.assert_not_called()

    def test_receipt_wins_over_stale_status(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"status.json", {"state": "polling"})
            m.atomic(d/"receipt.json", {"event": CONFIG["event"], "thread": THREAD, "message_id": THREAD})
            with patch.object(m.subprocess, "Popen") as never:
                self.assertEqual(m.launch(d), "queued")
                never.assert_not_called()

    def test_bad_json_retries_before_poll_error(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"config.json", dict(CONFIG, expires=10**12))
            m.atomic(d/"status.json", {"state": "registered"})
            with patch.object(m, "source", side_effect=json.JSONDecodeError("bad", "", 0)) as calls, patch.object(m.time, "sleep"), patch.object(m, "deliver") as delivery:
                m.run_event(d)
                self.assertEqual(calls.call_count, 5)
                self.assertEqual(delivery.call_args.args[2], "poll_error")

    def test_report_must_have_exact_marker_line(self):
        for text, good in (("some "+CONFIG["marker"], False), (CONFIG["marker"], True)):
            with patch.object(m, "source", return_value=agent()), patch.object(
                    m, "invoke", return_value=subprocess.CompletedProcess([], 0, text, "")):
                self.assertEqual(m.report_matches(CONFIG), good)

    def test_read_race_is_not_report(self):
        with patch.object(m, "source", side_effect=[agent(), agent("working", 7)]), patch.object(
                m, "invoke", return_value=subprocess.CompletedProcess([], 0, CONFIG["marker"], "")):
            self.assertFalse(m.report_matches(CONFIG))

    def deliver(self, directory, response):
        m.atomic(directory/"status.json", {"state": "polling"})
        with patch.object(m, "invoke", return_value=response) as run:
            state = m.deliver(directory, CONFIG, "report_ready")
            return state, run

    def test_receipt_and_no_duplicate(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            response = subprocess.CompletedProcess([], 0, f"Queued message {THREAD} for thread {THREAD}.", "")
            state, run = self.deliver(d, response)
            self.assertEqual(state, "queued")
            self.assertEqual(run.call_args.args[0][:4], ["codex", "queue", "--thread", THREAD])
            self.assertEqual(run.call_args.args[0][-1], "--resume")
            with patch.object(m, "invoke") as never:
                self.assertEqual(m.deliver(d, CONFIG, "report_ready"), "queued")
                never.assert_not_called()
            self.assertEqual((d/"receipt.json").stat().st_mode & 0o777, 0o600)

    def test_bad_receipt_and_nonzero_are_uncertain(self):
        for response in (subprocess.CompletedProcess([], 0, "not a receipt", ""),
                         subprocess.CompletedProcess([], 1, "", "failed"),
                         subprocess.CompletedProcess([], 0, f"Queued message {THREAD} for thread wrong.", "")):
            with tempfile.TemporaryDirectory() as t:
                d = Path(t)
                state, _ = self.deliver(d, response)
                self.assertEqual(state, "delivery_uncertain")
                with patch.object(m, "invoke") as never:
                    m.deliver(d, CONFIG, "report_ready")
                    never.assert_not_called()

    def test_interrupted_send_is_not_replayed(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"status.json", {"state": "sending"})
            with patch.object(m, "invoke") as never:
                self.assertEqual(m.deliver(d, CONFIG, "report_ready"), "delivery_uncertain")
                never.assert_not_called()

    def test_timeout_is_not_replayed(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"status.json", {"state": "polling"})
            with patch.object(m, "invoke", side_effect=subprocess.TimeoutExpired("codex", 30)):
                self.assertEqual(m.deliver(d, CONFIG, "report_ready"), "delivery_uncertain")

    def test_registration_rejects_task_reuse(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            args = type("Args", (), dict(repo=d, event="16-A-r1", task="different",
                marker=CONFIG["marker"], session="koe", thread=THREAD, pane="w2:p1",
                terminal="term_one", cwd="/tmp", adopt_completed=False, interval=1,
                grace=2, minutes=1))()
            (d/args.event).mkdir()
            m.atomic(d/args.event/"config.json", dict(CONFIG, branch=None))
            with patch.object(m, "root_for", return_value=d), patch.object(m, "source", return_value=agent()), self.assertRaises(ValueError):
                m.start(args)

    def test_five_query_errors_are_reported_once(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"config.json", dict(CONFIG, expires=10**12))
            m.atomic(d/"status.json", {"state": "registered"})
            with patch.object(m, "source", side_effect=RuntimeError()), patch.object(m.time, "sleep"), patch.object(m, "deliver") as delivery:
                m.run_event(d)
                delivery.assert_called_once()
                self.assertEqual(delivery.call_args.args[2], "poll_error")

    def test_identity_replacement_stops_immediately(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"config.json", CONFIG)
            m.atomic(d/"status.json", {"state": "registered"})
            with patch.object(m, "source", side_effect=m.SourceIdentityError()), patch.object(m, "deliver") as delivery:
                m.run_event(d)
                self.assertEqual(delivery.call_args.args[2], "source_identity_changed")

    def test_launch_receipt_prevents_startup_race(self):
        with tempfile.TemporaryDirectory() as t:
            d = Path(t)
            m.atomic(d/"status.json", {"state": "starting"})
            m.atomic(d/"launch.json", {"pid": 123})
            with patch.object(m.os, "kill"), patch.object(m.subprocess, "Popen") as never:
                self.assertIn("running", m.launch(d))
                never.assert_not_called()


if __name__ == "__main__":
    unittest.main()
