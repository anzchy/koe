"""Four acceptance scenarios for the unattended control plane.

Uses isolated fake tools and temporary repositories, never live GitHub or BLE.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from runtime import RunStore

SCRIPTS = Path(__file__).resolve().parent
SCOPE = dict(repo="anzchy/getseed-app", spec=26, issues=[27, 28],
             integration_branch="spec/retro", default_branch="master")
AUTH = dict(merge_spec=True, close_tasks=True, merge_default=False, device=False)


class UnattendedRecovery(unittest.TestCase):
    def make_store(self, root):
        store = RunStore(root)
        store.initialize("retro-flow", SCOPE, AUTH)
        store.register_task("task27", dict(issue=27, attempt="r1", head="a"*40))
        return store

    def test_report_event_persists_next_review_action(self):
        from listen import observe
        with tempfile.TemporaryDirectory() as temporary:
            store = self.make_store(Path(temporary)/"state")
            config = dict(adopt_completed=False, baseline_completion=10, grace=120)
            observed = observe(config, dict(agent_status="done", completion_seq=11),
                               True, 1, {})
            self.assertEqual(observed, "report_ready")
            result = store.accept_event(
                dict(id="agent-completed-r1", task_id="task27", attempt="r1", head="a"*40),
                [dict(id="dispatch-review-r1", task_id="task27", kind="audit",
                      payload=dict(reviewer="opus-auditor", head="a"*40))])
            self.assertTrue(result["ack_ready"])
            next_action = store.pending_actions()[0]
            self.assertEqual(next_action["kind"], "audit")
            # The same event is safe to consume again after any reconnect.
            store.accept_event(
                dict(id="agent-completed-r1", task_id="task27", attempt="r1", head="a"*40),
                [dict(id="dispatch-review-r1", task_id="task27", kind="audit",
                      payload=dict(reviewer="opus-auditor", head="a"*40))])
            self.assertEqual(len(store.pending_actions()), 1)

    def test_exit_after_ack_then_execute_same_pending_action(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)/"state"
            self.make_store(root)
            listener = Path(temporary)/"listener"
            listener.mkdir()
            thread = "00000000-0000-4000-8000-000000000001"
            (listener/"config.json").write_text(json.dumps(dict(
                event="done-r1", task="task27", thread=thread, run_store=str(root))))
            (listener/"receipt.json").write_text(json.dumps(dict(thread=thread)))
            (listener/"status.json").write_text(json.dumps(dict(state="queued")))
            child = """
import os,sys
from pathlib import Path
from runtime import RunStore
from listen import acknowledge
store=RunStore(Path(sys.argv[1]))
answer=store.accept_event(
 dict(id="done-r1",task_id="task27",attempt="r1",head="a"*40),
 [dict(id="inspect-head",task_id="task27",kind="inspect",payload={"head":"a"*40})])
if answer["ack_ready"]:
 acknowledge(Path(sys.argv[2]),sys.argv[3])
 print("ACK_READY",flush=True)
os._exit(73)
"""
            env = dict(os.environ, PYTHONPATH=str(SCRIPTS), PYTHONDONTWRITEBYTECODE="1")
            exited = subprocess.run([sys.executable, "-B", "-c", child, str(root), str(listener), thread],
                                    env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(exited.returncode, 73)
            self.assertEqual(exited.stdout.splitlines(), ["acknowledged", "ACK_READY"])
            self.assertEqual(json.loads((listener/"status.json").read_text())["state"], "acknowledged")
            restarted = RunStore(root)
            pending = restarted.pending_actions()
            self.assertEqual([a["id"] for a in pending], ["inspect-head"])
            claimed = restarted.claim("inspect-head", "restarted-instance")
            self.assertEqual(claimed["payload"]["head"], "a"*40)
            restarted.complete("inspect-head", "restarted-instance",
                               dict(inspected=True, evidence="isolated-test"))
            self.assertEqual(restarted.pending_actions(), [])
            self.assertEqual(restarted.load()["actions"]["inspect-head"]["status"],
                             "completed")


if __name__ == "__main__":
    unittest.main()
