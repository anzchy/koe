"""Exercise real control-plane components with isolated fake external tools."""
import copy
import json
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from runtime import RunStore


class ControlFlow(unittest.TestCase):
    def setup_dispatch(self, root, audit=False):
        from test_dispatch import Dispatch
        payload, _ = Dispatch().setup_task(root)
        if audit:
            payload.update(read_only=True, write_set=[], shared_files=[], owners={}, requires_app_build=False, read_strategy="git_objects", pane="w1:p1", terminal="term_opus", cwd="/tmp/auditor", branch="master", subject=dict(cwd="/tmp/subject", base="b"*40, head="c"*40))
        store = RunStore(root / "state")
        store.initialize("flow", dict(repo="anzchy/getseed-app", spec=26,
            issues=[27], integration_branch="spec/retro", default_branch="master"),
            dict(merge_spec=True, close_tasks=True, merge_default=False, device=False))
        store.register_task("T1", dict(issue=27, attempt="r1", head="a"*40))
        if audit:
            source = dict(session="koe", pane="w2:p1", terminal="term_impl",
                          cwd="/tmp/subject", branch="task/feature")
            store.register_task("producer", dict(issue=27, attempt="r1", head="c"*40, source=source))
            event = dict(id="completed-r1", task_id="producer", attempt="r1", head="c"*40, source=source)
        else:
            event = dict(id="completed-r1", task_id="T1", attempt="r1", head="a"*40)
        store.accept_event(event,
            [dict(id="dispatch1", task_id="T1", kind="audit" if audit else "dispatch", payload=payload)])
        return payload, store

    def test_completion_event_really_dispatches_review_once(self):
        from dispatch import execute_dispatch
        from test_dispatch import Dispatch
        from test_preflight import SNAP
        with tempfile.TemporaryDirectory() as temporary:
            payload, store = self.setup_dispatch(Path(temporary), audit=True)
            self.assertEqual(payload["write_set"], [])
            calls = []
            snapshot = copy.deepcopy(SNAP)
            snapshot["agent"].update(pane_id=payload["pane"], terminal_id=payload["terminal"],
                                     foreground_cwd=payload["cwd"])
            snapshot["git"].update(root=payload["cwd"], branch=payload["branch"], dirty=["user-note.md"])
            snapshot["subject"] = dict(payload["subject"], cwd=str(Path(payload["subject"]["cwd"]).resolve()), base_exists=True, head_exists=True, is_ancestor=True)
            from listen import acknowledge, atomic
            receipt_dir = Path(temporary)/"listener"
            receipt_dir.mkdir()
            thread = payload["thread"]
            atomic(receipt_dir/"config.json", dict(event="completed-r1", task="producer",
                                                   thread=thread, run_store=str(store.root)))
            atomic(receipt_dir/"receipt.json", dict(thread=thread))
            atomic(receipt_dir/"status.json", dict(state="queued"))
            with patch("sys.stdout"):
                acknowledge(receipt_dir, thread)
            def send(argv, **kwargs):
                if "listen.py" in " ".join(argv):
                    calls.append("listener")
                    return subprocess.CompletedProcess(argv,0,json.dumps(dict(event=payload["event_id"],state="started")),"")
                if "prompt" in argv:
                    calls.append("prompt")
                    return subprocess.CompletedProcess(argv,0,json.dumps({"result":{"type":"agent_prompted"}}),"")
                return subprocess.CompletedProcess(argv,0,json.dumps({"result":{"agent":dict(snapshot["agent"],agent_status="working")}}),"")
            with patch("dispatch.collect", return_value=snapshot):
                result = execute_dispatch(payload, store, "review-instance", run=send)
                execute_dispatch(payload, store, "review-instance", run=send)
            self.assertEqual(result["state"], "started")
            self.assertEqual(calls.count("prompt"), 1)
            self.assertLess(calls.index("listener"), calls.index("prompt"))
            self.assertEqual(store.load()["actions"]["dispatch1"]["status"], "completed")

    def test_branch_dependency_and_capability_fail_before_prompt(self):
        from dispatch import execute_dispatch
        from test_dispatch import Dispatch
        from test_preflight import SNAP
        for failure in ("branch", "dependency", "capability"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as temporary:
                payload, store = self.setup_dispatch(Path(temporary))
                snapshot = copy.deepcopy(SNAP)
                if failure == "branch":
                    snapshot["git"]["branch"] = "wrong-branch"
                elif failure == "dependency":
                    snapshot["packages"] = [dict(path="Package.swift", missing=["KoeDownload"])]
                else:
                    payload["requires_app_build"] = True
                    snapshot["capabilities"] = {}
                    root = Path(temporary)/"capability"
                    root.mkdir()
                    store = RunStore(root/"state")
                    store.initialize("capability", dict(repo="anzchy/getseed-app", spec=26,
                        issues=[27], integration_branch="spec/retro", default_branch="master"),
                        dict(merge_spec=True, close_tasks=True, merge_default=False, device=False))
                    store.register_task("T1", dict(issue=27, attempt="r1", head="a"*40))
                    store.accept_event(dict(id="done",task_id="T1",attempt="r1",head="a"*40),
                        [dict(id="dispatch1",task_id="T1",kind="dispatch",payload=payload)])
                calls = []
                with patch("dispatch.collect", return_value=snapshot):
                    result = execute_dispatch(payload, store, "blocked-instance", run=Dispatch().runner(calls))
                self.assertEqual(result["state"], "blocked")
                self.assertNotIn("prompt", calls)

    def test_reviews_merge_close_and_execute_successor_dispatch(self):
        from advance import advance_run
        from dispatch import execute_dispatch as real_dispatch
        from test_dispatch import Dispatch
        from test_advance import RuntimeIntegration, FakeGH
        from test_preflight import SNAP
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            store, _ = RuntimeIntegration().make_store(root)
            payload, _ = Dispatch().setup_task(root)
            payload["task_id"] = "task-13"
            store.register_task("task-13", dict(issue=13,status="ready",attempt="r1",head="a"*40,dispatch=payload))
            gh = FakeGH()
            gh.value["statusCheckRollup"].append(dict(name="optional-apple-probe", conclusion="SKIPPED"))
            gh.rows = [dict(number=13,parent=dict(number=10),assignees=[],
                labels=[dict(name="ready-for-agent")],
                blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            calls = []
            def dispatch(value, ledger, owner):
                return real_dispatch(value, ledger, owner, run=Dispatch().runner(calls))
            with patch("dispatch.collect",return_value=SNAP), patch("dispatch.execute_dispatch",side_effect=dispatch):
                result = advance_run(store,"task-12",gh,"workflow-instance",True)
                self.assertEqual(result["status"],"completed")
                self.assertEqual(gh.issue_value["state"],"CLOSED")
                self.assertEqual(calls.count("prompt"),1)
                advance_run(store,"task-12",gh,"resumed-instance",True)
            self.assertEqual(calls.count("prompt"),1)
            self.assertEqual(sum(x[:2]==["pr","merge"] for x in gh.writes),1)


if __name__ == "__main__":
    unittest.main()
