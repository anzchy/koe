import copy
from pathlib import Path
import tempfile
import unittest
from advance import AdvanceError,UncertainError,execute_action,make_plan,eligible_successors
from test_reports import BASE,HEAD,DIGEST,report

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
        v=state();g=FakeGH();p=make_plan(v,"task-12",g.pr(18),records())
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
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dict(event_id="task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            for index,action in enumerate(plan):advance_once(store,action["id"],"owner-"+str(index),g,execute=True)
            actions=store.load()["actions"]
            self.assertIn("task-13.dispatch",actions)
            self.assertEqual(actions["task-13.dispatch"]["depends_on"],[plan[-1]["id"]])
            self.assertIn("task-13.dispatch",[a["id"] for a in store.pending_actions()])


    def test_drains_merge_close_and_real_dispatch_bridge(self):
        from advance import advance_run
        from unittest.mock import patch
        import types,sys
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH();calls=[]
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dict(event_id="task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            def dispatch(payload,ledger,owner):
                calls.append(payload["task_id"])
                ledger.claim(payload["action_id"],owner)
                ledger.complete(payload["action_id"],owner,{"started":True})
                return {"started":True}
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch)}):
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
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dict(event_id="task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=1,nodes=[dict(number=12,state="CLOSED")]))]
            for i,a in enumerate(plan):advance_once(store,a["id"],"old-"+str(i),g,True)
            store=RunStore(root/"state")
            def dispatch(payload,ledger,owner):
                calls.append(payload["task_id"]);ledger.claim(payload["action_id"],owner)
                ledger.complete(payload["action_id"],owner,{"started":True});return {}
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch)}):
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

    def test_late_missing_successor_config_creates_no_partial_dispatch(self):
        from advance import advance_once
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t),[12,13,14]);g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dict(event_id="task13-r1")))
            for number in (13,14):
                g.rows.append(dict(number=number,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[])))
            for index,action in enumerate(plan[:-1]):advance_once(store,action["id"],"owner-"+str(index),g,True)
            with self.assertRaises(AdvanceError):advance_once(store,plan[-1]["id"],"schedule-owner",g,True)
            final=store.load()
            self.assertNotIn("task-13.dispatch",final["actions"])
            self.assertEqual(final["actions"][plan[-1]["id"]]["status"],"blocked")

    def test_dispatch_preflight_blocked_stops_drain_and_cli_nonzero(self):
        from advance import advance_run
        import advance,types,sys,io,contextlib
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as t:
            store,plan=self.make_store(Path(t));g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dict(event_id="task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
            def dispatch(payload,ledger,owner):
                ledger.claim(payload["action_id"],owner);ledger.block(payload["action_id"],owner,"preflight")
                return dict(state="blocked")
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch)}):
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
            store.register_task("task-13",dict(issue=13,status="ready",dispatch=dict(event_id="task13-r1")))
            g.rows=[dict(number=13,parent=dict(number=10),assignees=[],labels=[dict(name="ready-for-agent")],blockedBy=dict(totalCount=0,nodes=[]))]
            def dispatch(payload,ledger,owner):
                ledger.claim(payload["action_id"],owner)
                return dict(state="delivery_uncertain")
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch)}):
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
            with patch.dict(sys.modules,{"dispatch":types.SimpleNamespace(execute_dispatch=dispatch)}):
                self.assertEqual(advance_once(store,action["id"],"auditor",None,True),dict(started=True))
            self.assertTrue(calls[0]["read_only"])
            self.assertEqual(store.load()["actions"][action["id"]]["status"],"completed")


    def test_parallel_predecessors_do_not_redispatch_inflight_child(self):
        from advance import advance_once
        from runtime import RunStore
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);store,plan=self.make_store(root,[12,13,14,15]);g=FakeGH()
            store.register_task("task-13",dict(issue=13,status="done"))
            store.register_task("task-14",dict(issue=14,status="ready",dispatch=dict(event_id="task14-r1")))
            store.register_task("task-15",dict(issue=15,status="ready",dispatch=dict(event_id="task15-r1")))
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


if __name__=="__main__":unittest.main()
