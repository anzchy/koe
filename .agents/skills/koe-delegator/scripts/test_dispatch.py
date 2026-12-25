import copy,json
from pathlib import Path
import subprocess,tempfile,unittest
from unittest.mock import patch
from dispatch import execute_dispatch
from runtime import RunStore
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
            if "listen.py" in " ".join(argv):order.append("listener");return subprocess.CompletedProcess(argv,0,json.dumps({"event":"event1","state":"started"}),"")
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
    def test_listener_is_bound_to_dispatch_run_store(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_task(t);calls=[];order=[]
            delegate=self.runner(order)
            def run(argv,**kw):
                calls.append(argv)
                return delegate(argv,**kw)
            with patch("dispatch.collect",return_value=SNAP):
                result=execute_dispatch(p,s,"owner",run=run)
            self.assertEqual(result["state"],"started")
            listener=next(a for a in calls if "listen.py" in " ".join(a))
            self.assertIn("--run-store",listener)
            self.assertEqual(listener[listener.index("--run-store")+1],str(s.root))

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
class ActualAudit(unittest.TestCase):
    def setup_audit(self,root):
        p,_=Dispatch().setup_task(root)
        p.update(read_only=True,write_set=[],read_strategy="git_objects",requires_app_build=True,
            subject={"cwd":"/tmp/subject","base":"b"*40,"head":"c"*40})
        s=RunStore(Path(root)/"state")
        s.initialize("run1",dict(repo="anzchy/getseed-app",spec=26,issues=[28],integration_branch="spec/retro",default_branch="master"),dict(merge_spec=False,merge_default=False))
        s.register_task("T1",dict(issue=28))
        payload=dict(p);payload.pop("action_id")
        s.accept_event(dict(id="initial",task_id="T1"),[dict(id="dispatch1",task_id="T1",kind="audit",payload=payload)])
        snap=copy.deepcopy(SNAP);snap["git"]["dirty"]=["business.swift"]
        snap["packages"]=[dict(path="Package.swift",missing=["KoeDownload"])]
        snap["subject"]=dict(p["subject"],cwd=str(Path(p["subject"]["cwd"]).resolve()),base_exists=True,head_exists=True,is_ancestor=True)
        return p,s,snap

    def test_actual_audit_empty_writes_dispatches_once(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[]
            with patch("dispatch.collect",return_value=snap):
                out=execute_dispatch(p,s,"owner1",run=Dispatch().runner(calls))
                again=execute_dispatch(p,s,"owner2",run=Dispatch().runner(calls))
            self.assertEqual(out["state"],"started");self.assertEqual(out,again)
            self.assertEqual(calls.count("prompt"),1)
            self.assertEqual(s.load()["actions"]["dispatch1"]["status"],"completed")
            self.assertEqual(p["write_set"],[])

    def test_actual_audit_source_drift_sends_nothing(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[];snap["git"]["branch"]="changed"
            with patch("dispatch.collect",return_value=snap):out=execute_dispatch(p,s,"owner1",run=Dispatch().runner(calls))
            self.assertEqual(out["state"],"blocked");self.assertEqual(calls,[])

    def test_started_journal_completes_same_owner_without_send(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[]
            s.claim("dispatch1","owner1")
            result=dict(state="started",event_id=p["event_id"],task_id=p["task_id"])
            (s.root/"dispatch-dispatch1.json").write_text(json.dumps(dict(phase="started",result=result)))
            with patch("dispatch.collect",return_value=snap):out=execute_dispatch(p,s,"owner1",run=Dispatch().runner(calls))
            self.assertEqual(out,result)
            self.assertEqual(s.load()["actions"]["dispatch1"]["status"],"completed")
            self.assertEqual(calls,[])

    def test_expired_owner_does_not_complete_started_journal(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[]
            action=s.claim("dispatch1","owner1")
            result=dict(state="started",event_id=p["event_id"],task_id=p["task_id"])
            (s.root/"dispatch-dispatch1.json").write_text(json.dumps(dict(phase="started",result=result)))
            with patch("dispatch.time.time",return_value=action["lease_until"]+1),patch("dispatch.collect",return_value=snap):
                out=execute_dispatch(p,s,"owner1",run=Dispatch().runner(calls))
            self.assertEqual(out["state"],"uncertain")
            self.assertEqual(s.load()["actions"]["dispatch1"]["status"],"running")
            self.assertEqual(calls,[])

    def test_terminal_listener_receipt_never_sends_prompt(self):
        for state in ("queued","acknowledged","delivery_uncertain","registered"):
            with tempfile.TemporaryDirectory() as t:
                p,s,snap=self.setup_audit(t);calls=[]
                def run(argv,**kw):
                    calls.append(argv)
                    return subprocess.CompletedProcess(argv,0,json.dumps({"event":p["event_id"],"state":state}),"")
                with patch("dispatch.collect",return_value=snap):out=execute_dispatch(p,s,"owner1",run=run)
                self.assertEqual(out["state"],"blocked")
                self.assertFalse(any("prompt" in a for a in calls))

if __name__=="__main__":unittest.main()
