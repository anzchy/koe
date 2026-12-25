import copy,json
from pathlib import Path
import subprocess,tempfile,unittest
from unittest.mock import patch
from dispatch import execute_dispatch
from test_preflight import PLAN,SNAP

class Store:
    def __init__(self,root,payload):
        self.root=Path(root)
        p=dict(payload);p.pop("action_id",None)
        self.action=dict(id="dispatch1",task_id="T1",kind="dispatch",payload=p,status="pending",owner=None,result=None)
    def load(self):return dict(actions={"dispatch1":copy.deepcopy(self.action)})
    def claim(self,id,owner):self.action.update(status="running",owner=owner)
    def complete(self,id,owner,result):self.action.update(status="completed",result=result)
    def block(self,id,owner,reason):self.action.update(status="blocked",result=reason)

class Dispatch(unittest.TestCase):
    def setup_task(self,root):
        brief=Path(root)/"brief.md";brief.write_text("Do T1.\nT1-DONE")
        p=dict(PLAN,action_id="dispatch1",event_id="event1",thread="00000000-0000-4000-8000-000000000001",marker="T1-DONE",brief_file=str(brief))
        return p,Store(root,p)
    def runner(self,order,prompt_failure=False):
        def run(argv,**kw):
            if "listen.py" in " ".join(argv):order.append("listener");return subprocess.CompletedProcess(argv,0,"{}","")
            if "prompt" in argv:
                order.append("prompt")
                if prompt_failure:raise subprocess.TimeoutExpired("herdr",30)
                return subprocess.CompletedProcess(argv,0,json.dumps({"result":{"type":"agent_prompted"}}),"")
            order.append("get")
            a=dict(SNAP["agent"],agent_status="working")
            return subprocess.CompletedProcess(argv,0,json.dumps({"result":{"agent":a}}),"")
        return run
    def test_wrong_branch_prompt_zero(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);snap=copy.deepcopy(SNAP);snap["git"]["branch"]="wrong";order=[]
            with patch("dispatch.collect",return_value=snap):
                out=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"blocked");self.assertEqual(order,[])
    def test_listener_before_prompt_and_one_dispatch(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);order=[]
            with patch("dispatch.collect",return_value=SNAP):
                out=execute_dispatch(p,s,"owner",run=self.runner(order))
                again=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"started")
            self.assertEqual(out,again);self.assertEqual(order[:2],["listener","prompt"])
            self.assertEqual(order.count("prompt"),1)
    def test_missing_tool_prompt_zero(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);snap=copy.deepcopy(SNAP);snap["tools"]={};order=[]
            with patch("dispatch.collect",return_value=snap):out=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"blocked");self.assertEqual(order,[])
    def test_listener_failure_prevents_prompt(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);order=[]
            def run(argv,**kw):order.append(argv);return subprocess.CompletedProcess(argv,1,"","")
            with patch("dispatch.collect",return_value=SNAP):out=execute_dispatch(p,s,"owner",run=run)
            self.assertEqual(out["state"],"blocked");self.assertFalse(any("prompt" in a for a in order))
    def test_send_timeout_is_not_replayed(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);order=[]
            with patch("dispatch.collect",return_value=SNAP):
                out=execute_dispatch(p,s,"owner",run=self.runner(order,True))
                again=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"uncertain");self.assertEqual(again["state"],"uncertain")
            self.assertEqual(order.count("prompt"),1);self.assertEqual(s.action["status"],"running")
    def test_missing_dependency_prompt_zero(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);bad=copy.deepcopy(SNAP);bad["packages"]=[dict(path="Package.swift",missing=["KoeDownload"])];order=[]
            with patch("dispatch.collect",return_value=bad):out=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"blocked");self.assertEqual(order,[])

    def test_app_capability_unknown_prompt_zero(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);p["requires_app_build"]=True
            s=Store(t,p);order=[]
            with patch("dispatch.collect",return_value=SNAP):out=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"blocked");self.assertEqual(order,[])

    def test_confirmed_not_applied_allows_new_claim_to_send(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);order=[]
            with patch("dispatch.collect",return_value=SNAP):
                execute_dispatch(p,s,"old-owner",run=self.runner(order,True))
                s.action.update(status="pending",owner=None,result={"evidence":{"action_id":"dispatch1","kind":"dispatch","outcome":"not_applied","source":"herdr","observed_at":"2026-12-25T00:00:00Z"}})
                out=execute_dispatch(p,s,"new-owner",run=self.runner(order))
            self.assertEqual(out["state"],"started");self.assertEqual(order.count("prompt"),2)

    def test_presend_drift_stops_send(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);bad=copy.deepcopy(SNAP);bad["agent"]["terminal_id"]="new";order=[]
            with patch("dispatch.collect",side_effect=[SNAP,bad]):out=execute_dispatch(p,s,"owner",run=self.runner(order))
            self.assertEqual(out["state"],"blocked");self.assertEqual(order,["listener"])
    def test_dry_run_writes_nothing(self):
        with tempfile.TemporaryDirectory() as t:
            p,_=self.setup_task(t);before=sorted(Path(t).iterdir());order=[]
            with patch("dispatch.collect",return_value=SNAP):out=execute_dispatch(p,None,"owner",run=self.runner(order),dry_run=True)
            self.assertEqual(out["state"],"ready");self.assertEqual(order,[]);self.assertEqual(sorted(Path(t).iterdir()),before)
if __name__=="__main__":unittest.main()
