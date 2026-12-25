import copy
from pathlib import Path
import tempfile
import unittest
from advance import AdvanceError,UncertainError,execute_action,make_plan,eligible_successors
from test_reports import BASE,HEAD,DIGEST,report
from dispatch import validate_payload as validate_dispatch_payload

def records(device=False):
    result=[report()]
    for index,name in enumerate(("opus-auditor","agy-auditor")):
        value=report("audit");value.update(reviewer=name,artifact_sha256=str(index+1)*64);result.append(value)
    result[0]["criteria"]=[dict(id="complete",status="PASS",kind="device" if device else "automatic",artifact_sha256=DIGEST)]
    return result

def state(device=False):
    return dict(schema=1,run_id="r1",scope=dict(repo="anzchy/getseed-app",spec=10,issues=[12,13],integration_branch="spec/10-swift-core",default_branch="master"),
      authorization=dict(merge_spec=True,close_tasks=True,merge_default=False,device=device),tasks={"task-12":dict(task_id="task-12",issue=12,pr=18,base=BASE,head=HEAD,attempt="r1",required_checks=["swift"],required_ci=["product-tests"],required_criteria={"complete":"device" if device else "automatic"})},events={},actions={})

def pr():
    return dict(number=18,state="OPEN",isDraft=True,headRefOid=HEAD,baseRefOid=BASE,baseRefName="spec/10-swift-core",mergeable="MERGEABLE",mergeStateStatus="CLEAN",reviewDecision="",statusCheckRollup=[dict(name="product-tests",conclusion="SUCCESS")],unresolved_threads=0,mergeCommit=None)


def dispatch_config(root, task="task-13", event="task13-r1"):
    from test_preflight import PLAN
    brief=Path(root)/(task+".md")
    brief.write_text("Synthetic authorized task.\n"+task+"-DONE\n")
    return dict(PLAN,task_id=task,event_id=event,thread="00000000-0000-4000-8000-000000000001",
                marker=task+"-DONE",brief_file=str(brief))

class FakeGH:
    def __init__(self):
        self.value=pr();self.issue_value=dict(number=12,state="OPEN",comments=[]);self.writes=[];self.rows=[];self.fail_after_merge=False
    def pr(self,number):
        if self.fail_after_merge and self.value["state"]=="MERGED":raise UncertainError("lost")
        return copy.deepcopy(self.value)
    def viewer(self):return "maintainer"
    def issue(self,number):return copy.deepcopy(self.issue_value)
    def compare(self,head,merge):return dict(status="ahead",files=[])
    def open_issues(self):return copy.deepcopy(self.rows)
    def command(self,args):
        self.writes.append(args)
        if args[:2]==["pr","ready"]:self.value["isDraft"]=False
        elif args[:2]==["pr","merge"]:self.value.update(state="MERGED",mergeCommit=dict(oid="d"*40),mergeBaseParent=BASE,baseRefOid="d"*40)
        elif args[:2]==["issue","comment"]:self.issue_value["comments"].append(dict(body=Path(args[-1]).read_text(),author=dict(login="maintainer")))
        elif args[:2]==["issue","close"]:self.issue_value["state"]="CLOSED"
        return ""

class Advance(unittest.TestCase):
    def test_offline_verdict_cannot_satisfy_device_acceptance(self):
        value=state(True);evidence=records(True);evidence[1]["status"]="PASS(offline)"
        with self.assertRaises(ValueError):make_plan(value,"task-12",pr(),evidence)

    def test_merged_parent_must_be_reviewed_base(self):
        live=pr();live.update(state="MERGED",mergeCommit=dict(oid="d"*40),mergeBaseParent="e"*40)
        with self.assertRaises(AdvanceError):make_plan(state(),"task-12",live,records())

    def test_other_comment_author_cannot_fake_acceptance_record(self):
        v=state();g=FakeGH();plan=make_plan(v,"task-12",pr(),records())
        for action in plan[:2]:
            v["actions"][action["id"]]=action
            result=execute_action(v,action,g,records());action.update(status="completed",result=result)
        from advance import acceptance_marker
        g.issue_value["comments"].append(dict(body=acceptance_marker("task-12",HEAD),author=dict(login="foreign")))
        execute_action(v,plan[2],g,records())
        self.assertEqual(sum(c.get("author",{}).get("login")=="maintainer" for c in g.issue_value["comments"]),1)

    def test_order(self):
        p=make_plan(state(),"task-12",pr(),records())
        self.assertEqual([a["kind"] for a in p],["merge","verify","comment","close_issue","schedule"])
        self.assertEqual(p[1]["depends_on"],[p[0]["id"]])
    def test_required_ci_context_must_exist(self):
        value=state();value["tasks"]["task-12"]["required_ci"]=["product-tests"]
        live=pr();live["statusCheckRollup"]=[dict(name="unrelated",conclusion="SUCCESS")]
        with self.assertRaises(AdvanceError):make_plan(value,"task-12",live,records())

    def test_required_ci_all_same_name_runs_must_pass(self):
        live=pr()
        live["statusCheckRollup"]=[dict(name="product-tests",conclusion="FAILURE"),dict(name="product-tests",conclusion="SUCCESS")]
        with self.assertRaises(AdvanceError):make_plan(state(),"task-12",live,records())

    def test_nonrequired_skipped_is_not_a_failure(self):
        live=pr();live["statusCheckRollup"].append(dict(name="apple-probe",conclusion="SKIPPED"))
        self.assertEqual(len(make_plan(state(),"task-12",live,records())),5)
        for conclusion in ("FAILURE","CANCELLED","TIMED_OUT","ACTION_REQUIRED","PENDING",None):
            live["statusCheckRollup"][-1]["conclusion"]=conclusion
            with self.assertRaises(AdvanceError):make_plan(state(),"task-12",live,records())

    def test_required_skipped_cannot_pass(self):
        live=pr();live["statusCheckRollup"][0]["conclusion"]="SKIPPED"
        with self.assertRaises(AdvanceError):make_plan(state(),"task-12",live,records())

    def test_existing_dispatch_or_audit_wins_over_stale_ready_status(self):
        value=state();value["tasks"]["task-13"]=dict(issue=13,status="ready")
        rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
        for kind in ("dispatch","audit"):
            for status in ("pending","running","completed","uncertain"):
                value["actions"]={"old":dict(task_id="task-13",kind=kind,status=status)}
                self.assertEqual(eligible_successors(value,rows),[])

    def test_canonical_status_overrides_stale_phase(self):
        rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
        value=state();value["tasks"]["task-13"]=dict(issue=13,status="working",phase="ready")
        self.assertEqual(eligible_successors(value,rows),[])
        value["tasks"]["task-13"].update(status="ready",phase="working")
        self.assertEqual(eligible_successors(value,rows),[13])

    def test_fail_closed(self):
        cases=[]
        v=state();v["authorization"]["merge_spec"]=False;cases.append((v,pr(),records()))
        v=state();v["scope"]["integration_branch"]="master";cases.append((v,pr(),records()))
        p=pr();p["headRefOid"]="c"*40;cases.append((state(),p,records()))
        p=pr();p["statusCheckRollup"][0]["conclusion"]="FAILURE";cases.append((state(),p,records()))
        cases.append((state(),pr(),records()[:-1]))
        r=records();r[1]["status"]="CHANGES";cases.append((state(),pr(),r))
        v=state(True);v["authorization"]["device"]=False;cases.append((v,pr(),records(True)))
        r=records(True);r[0]["criteria"][0]["kind"]="automatic";cases.append((state(True),pr(),r))
        for v,p,r in cases:
            with self.subTest(v=v,p=p):
                with self.assertRaises(ValueError):make_plan(v,"task-12",p,r)
    def test_full_workflow_idempotent(self):
        v=state();v["tasks"]["task-13"]=dict(issue=13,status="ready");g=FakeGH();p=make_plan(v,"task-12",g.pr(18),records())
        for a in p:v["actions"][a["id"]]=a
        g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
        for a in p:
            result=execute_action(v,a,g,records());a.update(status="completed",result=result)
        self.assertEqual(result,{"eligible_issues":[13]});self.assertEqual(g.issue_value["state"],"CLOSED")
        count=len(g.writes)
        for a in p[:4]:execute_action(v,a,g,records())
        self.assertEqual(len(g.writes),count)
    def test_unknown_merge_no_close_or_duplicate(self):
        v=state();g=FakeGH();a=make_plan(v,"task-12",g.pr(18),records())[0]
        g.fail_after_merge=True
        with self.assertRaises(UncertainError):execute_action(v,a,g,records())
        self.assertEqual(g.issue_value["state"],"OPEN")
        g.fail_after_merge=False;self.assertTrue(execute_action(v,a,g,records())["reconciled"])
        self.assertEqual(sum(x[:2]==["pr","merge"] for x in g.writes),1)
    def test_predecessor_and_wrong_issue_no_write(self):
        v=state();g=FakeGH();p=make_plan(v,"task-12",pr(),records())
        with self.assertRaises(AdvanceError):execute_action(v,p[1],g,records())
        p[0]["payload"]["issue"]=10
        with self.assertRaises(AdvanceError):execute_action(v,p[0],g,records())
        self.assertFalse(g.writes)
    def test_missing_check_or_pending_device_rejected(self):
        r=records();r[0]["checks"]=[]
        with self.assertRaises(ValueError):make_plan(state(),"task-12",pr(),r)
        r=records(True);r[0]["criteria"][0]["status"]="PENDING"
        with self.assertRaises(ValueError):make_plan(state(True),"task-12",pr(),r)
    def test_open_blocker_or_assigned_not_ready(self):
        rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="OPEN")]))]
        self.assertEqual(eligible_successors(state(),rows),[])
        rows[0]["blockedBy"]["nodes"][0]["state"]="CLOSED";rows[0]["assignees"]=[dict(login="other")]
        self.assertEqual(eligible_successors(state(),rows),[])


class RuntimeIntegration(unittest.TestCase):
    def make_store(self, root, issues=None):
        import hashlib,json
        from runtime import RunStore
        value=state()
        if issues is not None:value["scope"]["issues"]=issues
        metadata=copy.deepcopy(value["tasks"]["task-12"])
        metadata["reports"]=[]
        metadata["source"]=dict(cwd=str(root))
        (root/".koe-evidence").mkdir()
        for index,entry in enumerate(records()):
            path=root/".koe-evidence"/f"evidence-{index}.json"
            path.write_text(json.dumps(entry))
            metadata["reports"].append(dict(path=str(path.relative_to(root)),sha256=hashlib.sha256(path.read_bytes()).hexdigest()))
        store=RunStore(root/"state")
        store.initialize("r1",value["scope"],value["authorization"])
        store.register_task("task-12",metadata)
        plan=make_plan(store.load(),"task-12",pr(),records())
        event=dict(id="accepted-r1",task_id="task-12",attempt="r1",base=BASE,head=HEAD,source=metadata["source"])
        store.accept_event(event,plan)
        return store,plan

    def test_real_store_claims_completes_and_reopens(self):
        from advance import advance_once
        from runtime import RunStore
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH()
            for index,action in enumerate(plan):
                store=RunStore(root/"state")
                advance_once(store,action["id"],"owner-"+str(index),g,execute=True)
            self.assertEqual(g.issue_value["state"],"CLOSED")
            self.assertTrue(all(a["status"]=="completed" for a in store.load()["actions"].values()))

    def test_uncertain_merge_lease_reconciles_without_remerge(self):
        import time
        from unittest.mock import patch
        from advance import advance_once
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH();g.fail_after_merge=True
            with patch("runtime.time.time",return_value=1000):
                with self.assertRaises(UncertainError):advance_once(store,plan[0]["id"],"first",g,execute=True)
            self.assertEqual(store.load()["actions"][plan[0]["id"]]["status"],"running")
            with patch("runtime.time.time",return_value=1400):store.recover()
            self.assertEqual(store.load()["actions"][plan[0]["id"]]["status"],"uncertain")
            self.assertEqual(sum(x[:2]==["pr","merge"] for x in g.writes),1)

    def test_successor_is_durable_before_schedule_complete(self):
        from advance import advance_once
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(Path(t),"task-13","task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            for index,action in enumerate(plan):advance_once(store,action["id"],"owner-"+str(index),g,execute=True)
            actions=store.load()["actions"]
            self.assertIn("task-13.dispatch",actions)
            self.assertEqual(actions["task-13.dispatch"]["depends_on"],[plan[-2]["id"]])
            self.assertIn("task-13.dispatch",[a["id"] for a in store.pending_actions()])


    def test_drains_merge_close_and_real_dispatch_bridge(self):
        from advance import advance_run
        from unittest.mock import patch
        import types,sys
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH();calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(Path(t),"task-13","task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            def dispatch(payload,ledger,owner):
                calls.append(payload["task_id"])
                ledger.claim(payload["action_id"],owner)
                ledger.complete(payload["action_id"],owner,{"started":True})
                return {"started":True}
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch,validate_payload=validate_dispatch_payload)}):
                result=advance_run(store,"task-12",g,"runner",True)
            self.assertEqual(result["status"],"completed")
            self.assertEqual(calls,["task-13"])
            self.assertEqual(g.issue_value["state"],"CLOSED")

    def test_restart_after_schedule_does_not_lose_dispatch(self):
        from advance import advance_run,advance_once
        from unittest.mock import patch
        import types,sys
        from runtime import RunStore
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH();calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(Path(t),"task-13","task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            for i,a in enumerate(plan):advance_once(store,a["id"],"old-"+str(i),g,True)
            store=RunStore(root/"state")
            def dispatch(payload,ledger,owner):
                calls.append(payload["task_id"]);ledger.claim(payload["action_id"],owner)
                ledger.complete(payload["action_id"],owner,{"started":True});return {}
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch,validate_payload=validate_dispatch_payload)}):
                result=advance_run(store,"task-12",g,"resumed",True)
            self.assertEqual(calls,["task-13"])
            self.assertEqual(result["status"],"completed")
            self.assertEqual(sum(x[:2]==["pr","merge"] for x in g.writes),1)


    def test_real_update_status_controls_eligibility(self):
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t))
            store.register_task("task-13",dict(issue=13,status="working",phase="ready"))
            rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
            self.assertEqual(eligible_successors(store.load(),rows),[])
            store.update_task("task-13",dict(status="ready"))
            self.assertEqual(eligible_successors(store.load(),rows),[13])
            for status in ("dispatched","working","inflight","done","blocked"):
                store.update_task("task-13",dict(status=status))
                self.assertEqual(eligible_successors(store.load(),rows),[])

    def test_missing_config_leaves_bad_unregistered_but_healthy_ready(self):
        from advance import advance_once
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t),[12,13,14]);g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(Path(t),"task-13","task13-r1")))
            for number in (13,14):
                g.rows.append(dict(number=number,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[])))
            for index,action in enumerate(plan[:-1]):advance_once(store,action["id"],"owner-"+str(index),g,True)
            result=advance_once(store,plan[-1]["id"],"schedule-owner",g,True)
            final=store.load()
            self.assertIn("14",result["blocked_issues"])
            self.assertIn("task-13.dispatch",final["actions"])
            self.assertEqual(final["actions"][plan[-1]["id"]]["status"],"blocked")

    def test_dispatch_preflight_blocked_stops_drain_and_cli_nonzero(self):
        from advance import advance_run
        import advance,types,sys,io,contextlib
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(Path(t),"task-13","task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
            def dispatch(payload,ledger,owner):
                ledger.claim(payload["action_id"],owner);ledger.block(payload["action_id"],owner,"preflight")
                return dict(state="blocked")
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch,validate_payload=validate_dispatch_payload)}):
                result=advance_run(store,"task-12",g,"runner",True)
                self.assertEqual(result["status"],"blocked")
                self.assertNotIn("task-13.dispatch",result["completed_actions"])
                with patch.object(sys,"argv",["advance.py","--store",str(Path(t)/"state"),"--task","task-12","--execute"]),patch("runtime.RunStore",return_value=store),patch.object(advance,"GitHub",return_value=g),contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(advance.main(),1)

    def test_unsettled_dispatch_is_not_recorded_completed(self):
        from advance import advance_run
        import types,sys
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(Path(t),"task-13","task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
            def dispatch(payload,ledger,owner):
                ledger.claim(payload["action_id"],owner)
                return dict(state="delivery_uncertain")
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch,validate_payload=validate_dispatch_payload)}):
                result=advance_run(store,"task-12",g,"runner",True)
            self.assertEqual(result["status"],"blocked")
            self.assertNotIn("task-13.dispatch",result["completed_actions"])
            self.assertEqual(store.load()["actions"]["task-13.dispatch"]["status"],"running")

    def test_audit_action_uses_readonly_dispatch_bridge(self):
        from advance import advance_once
        import types,sys
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));calls=[]
            metadata=store.load()["tasks"]["task-12"]
            action=dict(id="task-12.audit",task_id="task-12",kind="audit",payload=dict(read_only=True,write_set=[],read_strategy="git_objects",subject=dict(cwd="/synthetic",base=BASE,head=HEAD)))
            event=dict(id="audit-event",task_id="task-12",attempt="r1",base=BASE,head=HEAD,source=metadata["source"])
            store.accept_event(event,[action])
            def dispatch(payload,ledger,owner):
                calls.append(payload);ledger.claim(payload["action_id"],owner)
                ledger.complete(payload["action_id"],owner,dict(started=True))
                return dict(started=True)
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch,validate_payload=validate_dispatch_payload)}):
                self.assertEqual(advance_once(store,action["id"],"auditor",None,True),dict(started=True))
            self.assertTrue(calls[0]["read_only"])
            self.assertEqual(store.load()["actions"][action["id"]]["status"],"completed")


    def test_parallel_predecessors_do_not_redispatch_inflight_child(self):
        from advance import advance_once
        from runtime import RunStore
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root,[12,13,14,15]);g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="done"))
            store.register_task("task-14",dict(issue=14,status="ready",dispatch=dispatch_config(Path(t),"task-14","task14-r1")))
            store.register_task("task-15",dict(issue=15,status="ready",dispatch=dispatch_config(Path(t),"task-15","task15-r1")))
            # Predecessor13 schedules and completes child14 dispatch while issue14
            # remains OPEN, unassigned, with stale ready task metadata.
            first_schedule=dict(id="task-13.schedule.first",task_id="task-13",kind="schedule",payload={})
            first_event=dict(id="first-schedule",task_id="task-13")
            store.accept_event(first_event,[first_schedule])
            store.claim(first_schedule["id"],"first-scheduler")
            store.complete(first_schedule["id"],"first-scheduler",{})
            child=dict(id="task-14.dispatch",task_id="task-14",kind="dispatch",depends_on=[first_schedule["id"]],payload=dict(event_id="task14-r1"))
            store.accept_event(dict(id="child14-ready",task_id="task-14"),[child])
            store.claim(child["id"],"implementor")
            store.complete(child["id"],"implementor",dict(started=True))
            self.assertEqual(store.load()["tasks"]["task-14"]["status"],"ready")
            # After predecessor12 finishes, both14 and15 look ready on GitHub.
            for number in (14,15):
                g.rows.append(dict(number=number,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=2,nodes=[dict(number=12,state="CLOSED"),dict(number=13,state="CLOSED")])))
            for index,action in enumerate(plan):advance_once(store,action["id"],"second-"+str(index),g,True)
            state_after=RunStore(root/"state").load()
            self.assertIn("task-15.dispatch",state_after["actions"])
            self.assertEqual(state_after["actions"]["task-14.dispatch"]["depends_on"],[first_schedule["id"]])
            self.assertEqual(state_after["actions"]["task-14.dispatch"]["status"],"completed")

    def test_merge_readback_gate_error_stays_uncertain_then_reconciles(self):
        from advance import advance_once,reconcile_pending
        from unittest.mock import patch
        class ReadbackGH(FakeGH):
            fail_gate=True
            def pr(self,number):
                if self.value["state"]=="MERGED" and self.fail_gate:
                    raise AdvanceError("UNEXPECTED_MERGE_STRATEGY")
                return super().pr(number)
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=ReadbackGH()
            with patch("runtime.time.time",return_value=1000):
                with self.assertRaises(UncertainError):advance_once(store,plan[0]["id"],"first",g,True)
            self.assertEqual(store.load()["actions"][plan[0]["id"]]["status"],"running")
            with patch("runtime.time.time",return_value=1400):store.recover()
            self.assertEqual(store.load()["actions"][plan[0]["id"]]["status"],"uncertain")
            g.fail_gate=False
            reconcile_pending(store,g,"task-12")
            self.assertEqual(store.load()["actions"][plan[0]["id"]]["status"],"completed")
            self.assertEqual(sum(x[:2]==["pr","merge"] for x in g.writes),1)

def actual_dispatch_bridge(calls, busy=False, blocked_after_send=False, prompt_timeout=False, listener_state="started", terminal=None, collection_error=False):
    import contextlib,subprocess,json
    from unittest.mock import patch
    import dispatch
    from test_preflight import SNAP
    real=dispatch.execute_dispatch
    def tool(argv,**kwargs):
        if any(str(p).endswith("listen.py") for p in argv):
            event=argv[argv.index("--event")+1];calls.append(("listener",event))
            return subprocess.CompletedProcess(argv,0,json.dumps(dict(event=event,state=listener_state)),"")
        if "prompt" in argv:
            calls.append(("prompt",argv[-1]))
            if prompt_timeout:raise subprocess.TimeoutExpired("herdr",30)
            return subprocess.CompletedProcess(argv,0,json.dumps(dict(result=dict(type="agent_prompted"))),"")
        if argv[0]!="herdr" or argv[-2]!="get":raise AssertionError("only listener, prompt, and read-back are authorized")
        return subprocess.CompletedProcess(argv,0,json.dumps(dict(result=dict(agent=dict(SNAP["agent"],agent_status="blocked" if blocked_after_send else "working")))),"")
    snap=copy.deepcopy(SNAP)
    if busy:snap["agent"]["agent_status"]="working"
    if terminal:snap["agent"]["terminal_id"]=terminal
    def collect_snapshot(plan,**kwargs):
        if collection_error and plan["task_id"]=="task-13":raise AttributeError("synthetic collection failure")
        return copy.deepcopy(snap)
    @contextlib.contextmanager
    def context():
        with patch.object(dispatch,"collect",side_effect=collect_snapshot),patch.object(dispatch,"execute_dispatch",side_effect=lambda p,s,o:real(p,s,o,run=tool)):
            yield
    return context()


class R2Recovery(unittest.TestCase):
    make_store=RuntimeIntegration.make_store
    def ready_rows(self,*numbers):
        return [dict(number=n,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[])) for n in numbers]

    def test_legacy_status_reports_block_and_controlled_repair(self):
        from advance import advance_run
        from unittest.mock import patch
        for legacy in (None,"planned"):
            with self.subTest(legacy=legacy),tempfile.TemporaryDirectory() as t:
                root=Path(t);store,plan=self.make_store(root);g=FakeGH();g.rows=self.ready_rows(13);calls=[]
                store.register_task("task-13",dict(issue=13,status="pending",dispatch=dispatch_config(root)))
                original=store.load
                def legacy_load():
                    value=original()
                    if legacy is None:value["tasks"]["task-13"].pop("status",None)
                    else:value["tasks"]["task-13"]["status"]=legacy
                    return value
                with patch.object(store,"load",side_effect=legacy_load),actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"legacy",True)
                self.assertEqual(result["status"],"blocked")
                self.assertEqual(result["blocked_issues"]["13"],"SUCCESSOR_STATUS_MISSING_OR_UNKNOWN");self.assertFalse(calls)
                store.update_task("task-13",dict(status="ready"))
                with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"repaired",True)
                self.assertEqual(result["status"],"completed");self.assertEqual(sum(k=="prompt" for k,_ in calls),1)

    def test_dispatch_missing_then_filled_and_automatically_run(self):
        from advance import advance_run
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH();g.rows=self.ready_rows(13);calls=[]
            store.register_task("task-13",dict(issue=13,status="ready"))
            with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"first",True)
            self.assertEqual(result["status"],"blocked");self.assertNotIn("task-13.dispatch",store.load()["actions"])
            store.update_task("task-13",dict(dispatch=dispatch_config(root)))
            with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"second",True)
            self.assertEqual(result["status"],"completed");self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
            self.assertEqual(store.load()["actions"][plan[-1]["id"]]["attempt_number"],2)
            self.assertEqual(sum(x[:2]==["pr","merge"] for x in g.writes),1)

    def test_bad_marker_and_healthy_sibling_repair_without_replay(self):
        from advance import advance_run
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root,[12,13,14]);g=FakeGH();g.rows=self.ready_rows(13,14);calls=[]
            bad=dispatch_config(root);bad.pop("marker")
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=bad))
            store.register_task("task-14",dict(issue=14,status="ready",dispatch=dispatch_config(root,"task-14","task14-r1")))
            with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"first",True)
            self.assertEqual(result["status"],"blocked");self.assertEqual(result["blocked_issues"]["13"],"SUCCESSOR_DISPATCH_INVALID")
            healthy=copy.deepcopy(store.load()["actions"]["task-14.dispatch"]["definition"])
            self.assertEqual(store.load()["actions"]["task-14.dispatch"]["status"],"completed")
            self.assertNotIn("task-13.dispatch",store.load()["actions"])
            store.update_task("task-13",dict(dispatch=dispatch_config(root)))
            with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"second",True)
            self.assertEqual(result["status"],"completed");self.assertEqual(store.load()["actions"]["task-14.dispatch"]["definition"],healthy)
            self.assertEqual(sum(k=="prompt" for k,_ in calls),2)
            with actual_dispatch_bridge(calls):advance_run(store,"task-12",g,"third",True)
            self.assertEqual(sum(k=="prompt" for k,_ in calls),2)

    def test_busy_agent_can_resume_known_unsent_dispatch(self):
        from advance import advance_run
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH();g.rows=self.ready_rows(13);calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(root)))
            with actual_dispatch_bridge(calls,True):result=advance_run(store,"task-12",g,"busy",True)
            self.assertEqual(result["status"],"blocked");self.assertFalse(calls)
            self.assertEqual(store.load()["actions"]["task-13.dispatch"]["result"]["reason"],"preflight_failed")
            with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"idle",True)
            self.assertEqual(result["status"],"completed");self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
            final=store.load()["actions"]["task-13.dispatch"]
            self.assertEqual(final["attempt_number"],2)
            resumed=next(item for item in final["history"] if item["event"]=="resume_blocked")
            self.assertEqual(resumed["evidence"]["evidence"]["source"],"runtime")

    def test_new_round_supersedes_proven_unsent_reservation(self):
        from advance import advance_run,action_readback
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH();g.rows=self.ready_rows(13);calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(root)))
            with actual_dispatch_bridge(calls,True):advance_run(store,"task-12",g,"old",True)
            old=store.load()["actions"]["task-13.dispatch"]
            store.register_task("task-13-r2",dict(issue=13,status="ready",dispatch=dispatch_config(root,"task-13-r2","task13-r2")))
            store.supersede_blocked(old["id"],"task-13-r2",action_readback(old,"herdr"))
            self.assertEqual(store.load()["tasks"]["task-13"]["status"],"superseded")
            with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"new-round",True)
            self.assertEqual(result["status"],"completed");self.assertEqual(store.load()["actions"]["task-13-r2.dispatch"]["status"],"completed")
            self.assertEqual(store.load()["actions"][old["id"]]["status"],"superseded")
            self.assertEqual(sum(k=="prompt" for k,_ in calls),1)

    def test_generated_ids_are_stable_and_bounded(self):
        from advance import make_plan,bounded_id
        value=state();metadata=value["tasks"].pop("task-12")
        identifier="t"+"x"*63;metadata.update(task_id=identifier,attempt="a"+"z"*63);value["tasks"][identifier]=metadata
        evidence=records()
        for item in evidence:item.update(task_id=identifier,attempt=metadata["attempt"])
        self.assertTrue(all(len(a["id"])<=128 for a in make_plan(value,identifier,pr(),evidence)))
        value=bounded_id(identifier,"integration",metadata["attempt"],HEAD)
        self.assertLessEqual(len(value),128);self.assertEqual(value,bounded_id(identifier,"integration",metadata["attempt"],HEAD))
        self.assertNotEqual(value,bounded_id(identifier,"integration",metadata["attempt"],BASE))


    def test_postsend_blocked_reservation_survives_legacy_superseded_task(self):
        from advance import advance_run,action_readback
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH();g.rows=self.ready_rows(13);calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(root)))
            with actual_dispatch_bridge(calls,blocked_after_send=True):
                result=advance_run(store,"task-12",g,"first",True)
            old=store.load()["actions"]["task-13.dispatch"]
            self.assertEqual(old["status"],"blocked")
            self.assertEqual(old["result"]["reason"],"agent_requires_attention")
            self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
            store.register_task("task-13-r2",dict(issue=13,status="ready",dispatch=dispatch_config(root,"task-13-r2","task13-r2")))
            with self.assertRaises(ValueError):
                store.supersede_blocked(old["id"],"task-13-r2",action_readback(old,"herdr"))
            with self.assertRaises(ValueError):
                store.update_task("task-13",dict(status="superseded"))
            # Read a legacy persisted state produced by the formerly unguarded
            # task-status update. Do not mutate action history or its send journal.
            actual_load=store.load
            def legacy_load():
                state=actual_load();state["tasks"]["task-13"]["status"]="superseded";return state
            with patch.object(store,"load",side_effect=legacy_load),actual_dispatch_bridge(calls):
                result=advance_run(store,"task-12",g,"second",True)
            self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
            self.assertEqual(result["status"],"blocked")
            self.assertNotIn("task-13-r2.dispatch",store.load()["actions"])

    def test_blocked_attention_and_unknown_reasons_still_own_issue(self):
        from advance import issue_has_dispatch
        from runtime import PRESEND_REASONS
        state_value=state();state_value["tasks"]["old"]=dict(issue=13,status="superseded")
        for kind in ("dispatch","audit"):
            for reason in ("agent_requires_attention","unexpected_failure",None):
                state_value["actions"]={"old-action":dict(kind=kind,status="blocked",task_id="old",result={"reason":reason})}
                self.assertTrue(issue_has_dispatch(state_value,13))
            for reason in PRESEND_REASONS:
                state_value["actions"]={"old-action":dict(kind=kind,status="blocked",task_id="old",result={"reason":reason})}
                self.assertFalse(issue_has_dispatch(state_value,13))
            state_value["actions"]={"old-action":dict(kind=kind,status="superseded",task_id="old",result={"reason":"agent_requires_attention"})}
            self.assertFalse(issue_has_dispatch(state_value,13))


    def test_local_runtime_proof_cannot_clear_uncertain_sent_prompt(self):
        from advance import advance_run,action_readback,resume_local_action,issue_has_dispatch
        from unittest.mock import patch
        import time
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root);g=FakeGH();g.rows=self.ready_rows(13);calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(root)))
            with actual_dispatch_bridge(calls,prompt_timeout=True):
                result=advance_run(store,"task-12",g,"first",True)
            self.assertEqual(result["status"],"blocked")
            self.assertEqual(sum(kind=="prompt" for kind,_ in calls),1)
            future=time.time()+1000
            with patch("runtime.time.time",return_value=future):store.recover()
            action=store.load()["actions"]["task-13.dispatch"]
            self.assertEqual(action["status"],"uncertain")
            with self.assertRaises(ValueError):
                store.reconcile(action["id"],"not_applied",action_readback(action,"runtime"))
            self.assertFalse(resume_local_action(store,action))
            self.assertTrue(issue_has_dispatch(store.load(),13))
            store.register_task("task-13-r2",dict(issue=13,status="ready",dispatch=dispatch_config(root,"task-13-r2","task13-r2")))
            with actual_dispatch_bridge(calls):
                result=advance_run(store,"task-12",g,"second",True)
            self.assertEqual(result["status"],"blocked")
            self.assertEqual(sum(kind=="prompt" for kind,_ in calls),1)
            self.assertNotIn("task-13-r2.dispatch",store.load()["actions"])



class LifecycleMatrix(unittest.TestCase):
    """Real store/dispatcher lifecycle, mocking only external observations."""
    make_store=RuntimeIntegration.make_store
    ready_rows=R2Recovery.ready_rows
    def setup_round(self, root, issues=(12,13)):
        store,plan=self.make_store(root,list(issues));g=FakeGH();g.rows=self.ready_rows(*issues[1:])
        store.register_task("task-13",dict(issue=13,status="ready",dispatch=dispatch_config(root)))
        return store,plan,g,[]

    def test_sent_attention_applied_proof_finishes_delivery_without_reprompt(self):
        from advance import advance_run,action_readback
        from itertools import product
        from unittest.mock import patch
        import time
        for source,delivery in product(("herdr","codex"),("attention","timeout")):
            with self.subTest(source=source,delivery=delivery),tempfile.TemporaryDirectory() as t:
                store,plan,g,calls=self.setup_round(Path(t))
                with actual_dispatch_bridge(calls,blocked_after_send=delivery=="attention",prompt_timeout=delivery=="timeout"):
                    first=advance_run(store,"task-12",g,"first",True)
                if delivery=="timeout":
                    with patch("runtime.time.time",return_value=time.time()+1000):store.recover()
                old=store.load()["actions"]["task-13.dispatch"]
                self.assertEqual(first["status"],"blocked")
                rejected=(("applied","runtime"),)+((("not_applied","herdr"),) if delivery=="attention" else ())
                for outcome,origin in rejected:
                    with self.assertRaises(ValueError):
                        if outcome=="applied":store.reconcile(old["id"],outcome,action_readback(old,origin,outcome))
                        else:
                            store.register_task("not-sent-replacement",dict(issue=13,status="ready"))
                            store.supersede_action(old["id"],"not-sent-replacement",action_readback(old,origin,outcome))
                store.reconcile(old["id"],"applied",action_readback(old,source,"applied"))
                with actual_dispatch_bridge(calls):
                    import dispatch
                    receipt=dispatch.execute_dispatch(old["payload"],store,"already-delivered")
                    self.assertEqual(receipt["state"],"started")
                    second=advance_run(store,"task-12",g,"readback",True)
                    third=advance_run(store,"task-12",g,"restart",True)
                self.assertEqual(second["status"],"completed");self.assertEqual(third["status"],"completed")
                self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
                self.assertEqual(store.load()["actions"][old["id"]]["status"],"completed")

    def test_unknown_delivery_new_round_requires_fresh_remote_proof_matrix(self):
        from advance import advance_run,action_readback
        from unittest.mock import patch
        import time
        for obstruction in ("queued_listener","terminal_changed"):
            with self.subTest(obstruction=obstruction),tempfile.TemporaryDirectory() as t:
                root=Path(t);store,plan,g,calls=self.setup_round(root)
                with actual_dispatch_bridge(calls,prompt_timeout=True):advance_run(store,"task-12",g,"timeout",True)
                with patch("runtime.time.time",return_value=time.time()+1000):store.recover()
                old=store.load()["actions"]["task-13.dispatch"]
                store.register_task("task-13-r2",dict(issue=13,status="ready",dispatch=dispatch_config(root,"task-13-r2","task13-r2")))
                with self.assertRaises(ValueError):store.supersede_action(old["id"],"task-13-r2",action_readback(old,"runtime"))
                readback=action_readback(old,"herdr")
                store.reconcile(old["id"],"not_applied",readback)
                with self.assertRaises(ValueError):
                    store.supersede_action(old["id"],"task-13-r2",readback)
                options={"listener_state":"queued"} if obstruction=="queued_listener" else {"terminal":"replacement"}
                with actual_dispatch_bridge(calls,**options):result=advance_run(store,"task-12",g,"obstructed",True)
                self.assertEqual(result["status"],"blocked")
                current=store.load()["actions"][old["id"]]
                if current["status"]=="running":
                    with patch("runtime.time.time",return_value=time.time()+1000):store.recover()
                    current=store.load()["actions"][old["id"]]
                store.supersede_action(old["id"],"task-13-r2",action_readback(current,"herdr"))
                with actual_dispatch_bridge(calls):
                    done=advance_run(store,"task-12",g,"replacement",True)
                    again=advance_run(store,"task-12",g,"restart",True)
                self.assertEqual(done["status"],"completed");self.assertEqual(again["status"],"completed")
                self.assertEqual(sum(k=="prompt" for k,_ in calls),2)
                self.assertEqual(store.load()["actions"][old["id"]]["status"],"superseded")
                self.assertTrue(store.load()["actions"][old["id"]]["history"])

    def test_unexpected_collection_failure_isolated_and_never_replayed(self):
        from advance import advance_run
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan,g,calls=self.setup_round(root,(12,13,14))
            store.register_task("task-14",dict(issue=14,status="ready",dispatch=dispatch_config(root,"task-14","task14-r1")))
            with actual_dispatch_bridge(calls,collection_error=True):
                first=advance_run(store,"task-12",g,"first",True)
            self.assertEqual(first["status"],"blocked")
            self.assertEqual(store.load()["actions"]["task-14.dispatch"]["status"],"completed")
            self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
            self.assertEqual(store.load()["actions"]["task-13.dispatch"]["status"],"blocked")

    def test_bad_schema_and_missing_brief_isolated_from_healthy_sibling_matrix(self):
        from advance import advance_run
        corruptions=("required_tools","session","other_writes","thread","brief")
        for field in corruptions:
            for legacy_action in (False,True):
                with self.subTest(field=field,legacy_action=legacy_action),tempfile.TemporaryDirectory() as t:
                    root=Path(t);store,plan,g,calls=self.setup_round(root,(12,13,14))
                    bad=dispatch_config(root)
                    if field=="other_writes":bad[field]={"T9":None}
                    elif field=="thread":bad[field]=7
                    elif field!="brief":bad[field]=None
                    store.update_task("task-13",dict(dispatch=bad))
                    store.register_task("task-14",dict(issue=14,status="ready",dispatch=dispatch_config(root,"task-14","task14-r1")))
                    if legacy_action:
                        payload=dict(bad,action_id="task-13.dispatch",origin_schedule=plan[-1]["id"])
                        store.accept_event(dict(id="legacy-bad",task_id="task-13"),[dict(id="task-13.dispatch",task_id="task-13",kind="dispatch",payload=payload)])
                    if field=="brief":Path(bad["brief_file"]).unlink()
                    with actual_dispatch_bridge(calls):result=advance_run(store,"task-12",g,"first",True)
                    self.assertEqual(result["status"],"blocked")
                    self.assertEqual(store.load()["actions"]["task-14.dispatch"]["status"],"completed")
                    self.assertEqual(sum(k=="prompt" for k,_ in calls),1)
                    new="task-13-r2";store.register_task(new,dict(issue=13,status="ready",dispatch=dispatch_config(root,new,"task13-r2")))
                    if legacy_action:
                        from advance import action_readback
                        old=store.load()["actions"]["task-13.dispatch"]
                        store.supersede_action(old["id"],new,action_readback(old))
                    else:
                        from runtime import definition_digest
                        import time
                        old=store.load()["tasks"]["task-13"]
                        proof=dict(evidence=dict(task_id="task-13",outcome="not_started",source="runtime",observed_at=time.time(),task_sha256=definition_digest(old)))
                        store.supersede_unstarted_task("task-13",new,proof)
                    with actual_dispatch_bridge(calls):
                        done=advance_run(store,"task-12",g,"replacement",True)
                        again=advance_run(store,"task-12",g,"restart",True)
                    self.assertEqual(done["status"],"completed");self.assertEqual(again["status"],"completed")
                    self.assertEqual(sum(k=="prompt" for k,_ in calls),2)

if __name__=="__main__":unittest.main()
