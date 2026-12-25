import copy,json,time,hashlib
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
        definition=dict(id="dispatch1",task_id="T1",kind="dispatch",payload=p,depends_on=[])
        self.action=dict(definition,definition=definition,status="pending",owner=None,result=None)
    def load(self):return dict(actions={"dispatch1":copy.deepcopy(self.action)})
    def claim(self,id,owner):
        number=self.action.get("attempt_number",0)+1
        digest=hashlib.sha256(json.dumps(self.action["definition"],sort_keys=True,separators=(",",":"),ensure_ascii=False).encode()).hexdigest()
        permission=self.action.pop("replay_authorization",None)
        self.action.update(status="running",owner=owner,attempt_number=number,
            definition_sha256=digest,claimed_at=time.time(),lease_until=time.time()+300,
            attempt_authorization=permission,result=None)
        return copy.deepcopy(self.action)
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
                evidence=dict(action_id="dispatch1",kind="dispatch",outcome="not_applied",source="herdr",
                    observed_at=time.time(),attempt_number=1,definition_sha256=s.action["definition_sha256"])
                s.action.update(status="pending",owner=None,replay_authorization=dict(action_id="dispatch1",
                    definition_sha256=s.action["definition_sha256"],from_attempt=1,for_attempt=2,evidence=evidence))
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

class ReplayRecovery(unittest.TestCase):
    setup_audit=ActualAudit.setup_audit
    def evidence(self,store):
        a=store.load()["actions"]["dispatch1"]
        return {"evidence":dict(action_id=a["id"],kind=a["kind"],outcome="not_applied",
            source="herdr",observed_at=time.time(),attempt_number=a["attempt_number"],
            definition_sha256=a["definition_sha256"])}
    def expire(self,store):
        a=store.load()["actions"]["dispatch1"]
        with patch("runtime.time.time",return_value=a["lease_until"]+1):store.recover()
    def test_each_uncertain_send_needs_a_new_attempt_readback(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[]
            with patch("dispatch.collect",return_value=snap):
                self.assertEqual(execute_dispatch(p,s,"A",run=Dispatch().runner(calls,True))["state"],"uncertain")
                self.expire(s);old=self.evidence(s);s.reconcile("dispatch1","not_applied",old)
                self.assertEqual(execute_dispatch(p,s,"B",run=Dispatch().runner(calls,True))["state"],"uncertain")
                self.assertEqual(calls.count("prompt"),2)
                self.assertEqual(execute_dispatch(p,s,"B",run=Dispatch().runner(calls))["state"],"uncertain")
                with self.assertRaises(ValueError):execute_dispatch(p,s,"C",run=Dispatch().runner(calls))
                self.expire(s)
                self.assertEqual(execute_dispatch(p,s,"C",run=Dispatch().runner(calls))["state"],"uncertain")
                with self.assertRaises(ValueError):s.reconcile("dispatch1","not_applied",old)
                self.assertEqual(calls.count("prompt"),2)
                s.reconcile("dispatch1","not_applied",self.evidence(s))
                self.assertEqual(execute_dispatch(p,s,"C",run=Dispatch().runner(calls))["state"],"started")
                self.assertEqual(calls.count("prompt"),3)
    def test_crash_around_replay_intent_requires_fresh_readback(self):
        import dispatch
        class Crash(BaseException):pass
        for when in ("before","after"):
            with tempfile.TemporaryDirectory() as t:
                p,s,snap=self.setup_audit(t);calls=[]
                with patch("dispatch.collect",return_value=snap):
                    execute_dispatch(p,s,"A",run=Dispatch().runner(calls,True))
                    self.expire(s);s.reconcile("dispatch1","not_applied",self.evidence(s))
                    real_atomic=dispatch.atomic
                    def interrupted(path,value):
                        target=value.get("phase")=="sending" and value.get("attempt_number")==2
                        if target and when=="before":raise Crash()
                        real_atomic(path,value)
                        if target and when=="after":raise Crash()
                    with patch("dispatch.atomic",side_effect=interrupted),self.assertRaises(Crash):
                        execute_dispatch(p,s,"B",run=Dispatch().runner(calls))
                    self.assertEqual(calls.count("prompt"),1)
                    self.assertEqual(execute_dispatch(p,s,"B",run=Dispatch().runner(calls))["state"],"uncertain")
                    self.expire(s)
                    self.assertEqual(execute_dispatch(p,s,"C",run=Dispatch().runner(calls))["state"],"uncertain")
                    s.reconcile("dispatch1","not_applied",self.evidence(s))
                    self.assertEqual(execute_dispatch(p,s,"C",run=Dispatch().runner(calls))["state"],"started")
                    self.assertEqual(calls.count("prompt"),2)

    def test_listener_presend_failure_can_resume_once(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[];bad=copy.deepcopy(snap);bad["git"]["branch"]="wrong"
            with patch("dispatch.collect",side_effect=[snap,bad]):
                self.assertEqual(execute_dispatch(p,s,"A",run=Dispatch().runner(calls))["state"],"blocked")
            self.assertNotIn("prompt",calls)
            s.resume_blocked("dispatch1",self.evidence(s))
            with patch("dispatch.collect",return_value=snap):
                self.assertEqual(execute_dispatch(p,s,"B",run=Dispatch().runner(calls))["state"],"started")
            self.assertEqual(calls.count("prompt"),1)

    def test_sent_attention_cannot_be_reset_as_local_preflight(self):
        with tempfile.TemporaryDirectory() as t:
            p,s,snap=self.setup_audit(t);calls=[]
            delegate=Dispatch().runner(calls)
            def run(argv,**kwargs):
                if argv[0]=="herdr" and "get" in argv:
                    calls.append("get")
                    return subprocess.CompletedProcess(argv,0,json.dumps({"result":{"agent":dict(SNAP["agent"],agent_status="blocked")}}),"")
                return delegate(argv,**kwargs)
            with patch("dispatch.collect",return_value=snap):
                self.assertEqual(execute_dispatch(p,s,"A",run=run)["state"],"blocked")
                with self.assertRaises(ValueError):s.resume_blocked("dispatch1",self.evidence(s))
                self.assertEqual(execute_dispatch(p,s,"B",run=run)["state"],"blocked")
            self.assertEqual(calls.count("prompt"),1)

    def test_invalid_payload_rejected_before_source_collection(self):
        for key,value in (("pane","wrong"),("branch","task/../escape"),("head","short"),("cwd","relative"),("read_only",True)):
            with tempfile.TemporaryDirectory() as t:
                p,_=Dispatch().setup_task(t);p[key]=value
                with patch("dispatch.collect") as collect, self.assertRaises(ValueError):
                    execute_dispatch(p,None,"owner",dry_run=True)
                collect.assert_not_called()

    def test_local_preflight_blocker_can_resume_after_evidence(self):
        for failure in ("busy","wrong_branch"):
            with tempfile.TemporaryDirectory() as t:
                p,s,snap=self.setup_audit(t);calls=[];bad=copy.deepcopy(snap)
                if failure=="busy":bad["agent"]["agent_status"]="working"
                else:bad["git"]["branch"]="wrong"
                with patch("dispatch.collect",return_value=bad):
                    self.assertEqual(execute_dispatch(p,s,"A",run=Dispatch().runner(calls))["state"],"blocked")
                self.assertEqual(calls,[]);s.resume_blocked("dispatch1",self.evidence(s))
                with patch("dispatch.collect",return_value=snap):
                    self.assertEqual(execute_dispatch(p,s,"B",run=Dispatch().runner(calls))["state"],"started")
                    execute_dispatch(p,s,"B",run=Dispatch().runner(calls))
                self.assertEqual(calls.count("prompt"),1)

class LegacyPayload(unittest.TestCase):
    def setup_real(self,root,changes=None):
        p,_=Dispatch().setup_task(root);p.update(changes or {})
        s=RunStore(Path(root)/"state")
        s.initialize("run1",dict(repo="anzchy/getseed-app",spec=26,issues=[28],integration_branch="spec/retro",default_branch="master"),dict(merge_spec=False,merge_default=False))
        s.register_task("T1",dict(issue=28));payload=dict(p);payload.pop("action_id")
        s.accept_event(dict(id="initial",task_id="T1"),[dict(id="dispatch1",task_id="T1",kind="dispatch",payload=payload)])
        return p,s

    def test_schema_errors_are_dispatch_errors_before_registration(self):
        from dispatch import validate_payload,DispatchError
        cases=[("required_tools",None),("session",None),("other_writes",{"T9":None}),
            ("thread",7),("owners",{"Package.swift":None}),("shared_files",{}),
            ("allowed_dirty",[7]),("required_products",None),("build_executor",[]),
            ("requires_app_build",None),("subject",7),("brief_file",7)]
        with tempfile.TemporaryDirectory() as t:
            p,_=Dispatch().setup_task(t)
            for key,value in cases:
                with self.subTest(key=key):
                    bad=dict(p);bad[key]=value
                    with self.assertRaises(DispatchError):validate_payload(bad)
                    with patch("dispatch.collect") as collect,self.assertRaises(DispatchError):
                        execute_dispatch(bad,None,"A",dry_run=True)
                    collect.assert_not_called()
            for invalid in (None,[],7):
                with self.assertRaises(DispatchError):validate_payload(invalid)

    def test_legacy_invalid_payload_is_claimed_and_safely_blocked(self):
        for changes in ({"required_tools":None},{"session":None},{"other_writes":{"T9":None}},{"thread":7}):
            with self.subTest(changes=changes),tempfile.TemporaryDirectory() as t:
                p,s=self.setup_real(t,changes);calls=[]
                with patch("dispatch.collect") as collect:
                    result=execute_dispatch(p,s,"A",run=Dispatch().runner(calls))
                self.assertEqual(result,dict(state="blocked",reason="invalid_payload"));collect.assert_not_called()
                action=s.load()["actions"]["dispatch1"]
                self.assertEqual(action["status"],"blocked");self.assertEqual(action["attempt_number"],1)
                self.assertEqual(action["result"]["reason"],"invalid_payload");self.assertEqual(calls,[])

    def test_disappeared_brief_is_blocked_before_collect(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_real(t);Path(p["brief_file"]).unlink()
            with patch("dispatch.collect") as collect:
                result=execute_dispatch(p,s,"A",run=lambda *a,**kw:self.fail("external invoked"))
            self.assertEqual(result["reason"],"brief_unavailable");collect.assert_not_called()
            self.assertEqual(s.load()["actions"]["dispatch1"]["status"],"blocked")

    def test_collect_type_and_attribute_errors_become_recoverable_local_blocks(self):
        for error in (TypeError,AttributeError):
            with self.subTest(error=error),tempfile.TemporaryDirectory() as t:
                p,s=self.setup_real(t);calls=[]
                with patch("dispatch.collect",side_effect=error("bad collector")):
                    result=execute_dispatch(p,s,"A",run=Dispatch().runner(calls))
                self.assertEqual(result["reason"],"preflight_collection_failed");self.assertEqual(calls,[])
                s.resume_blocked("dispatch1",ReplayRecovery().evidence(s))
                with patch("dispatch.collect",return_value=SNAP):
                    self.assertEqual(execute_dispatch(p,s,"B",run=Dispatch().runner(calls))["state"],"started")
                self.assertEqual(calls.count("prompt"),1)

    def test_send_intent_preserves_uncertain_on_payload_or_collection_failure(self):
        from dispatch import atomic
        for failure in ("schema","brief","collect"):
            for phase in ("sending","sent","started"):
                with self.subTest(failure=failure,phase=phase),tempfile.TemporaryDirectory() as t:
                    p,s=self.setup_real(t,{"thread":7} if failure=="schema" else None)
                    s.claim("dispatch1","A")
                    atomic(s.root/"dispatch-dispatch1.json",dict(phase=phase,attempt_number=1,send_started_at=time.time()))
                    if failure=="brief":Path(p["brief_file"]).unlink()
                    with patch("dispatch.collect",side_effect=TypeError("collector failed")):
                        result=execute_dispatch(p,s,"A",run=lambda *a,**kw:self.fail("external invoked"))
                    self.assertEqual(result["state"],"uncertain")
                    self.assertEqual(s.load()["actions"]["dispatch1"]["status"],"running")

    def test_post_intent_type_error_never_becomes_presend_block(self):
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_real(t);calls=[];delegate=Dispatch().runner(calls)
            def run(argv,**kwargs):
                if "prompt" in argv:calls.append("prompt");raise AttributeError("transport malformed")
                return delegate(argv,**kwargs)
            with patch("dispatch.collect",return_value=SNAP):result=execute_dispatch(p,s,"A",run=run)
            self.assertEqual(result["state"],"uncertain")
            self.assertEqual(s.load()["actions"]["dispatch1"]["status"],"running")
            self.assertEqual(calls.count("prompt"),1)

    def test_reconciled_applied_cli_returns_completed_delivery_without_brief(self):
        import contextlib,io
        from dispatch import main
        with tempfile.TemporaryDirectory() as t:
            p,s=self.setup_real(t);calls=[]
            with patch("dispatch.collect",return_value=SNAP):execute_dispatch(p,s,"A",run=Dispatch().runner(calls,True))
            ReplayRecovery().expire(s)
            proof=ReplayRecovery().evidence(s);proof["evidence"]["outcome"]="applied"
            s.reconcile("dispatch1","applied",proof);Path(p["brief_file"]).unlink()
            payload=Path(t)/"payload.json";payload.write_text(json.dumps(p));output=io.StringIO()
            with patch("sys.argv",["dispatch.py","--payload",str(payload),"--store",str(s.root)]),patch("dispatch.collect") as collect,contextlib.redirect_stdout(output):
                self.assertEqual(main(),0)
            result=json.loads(output.getvalue());self.assertEqual(result["state"],"started")
            self.assertEqual(result["delivery"],"already_completed");collect.assert_not_called()
            self.assertEqual(calls.count("prompt"),1)

if __name__=="__main__":unittest.main()
