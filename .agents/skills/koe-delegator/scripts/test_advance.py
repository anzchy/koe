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
    def make_store(self, root):
        import hashlib,json
        from runtime import RunStore
        value=state()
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
            store.register_task("task-13",dict(issue=13,phase="ready",dispatch=dict(event_id="task13-r1")))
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
            store.register_task("task-13",dict(issue=13,phase="ready",dispatch=dict(event_id="task13-r1")))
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
            store.register_task("task-13",dict(issue=13,phase="ready",dispatch=dict(event_id="task13-r1")))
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


if __name__=="__main__":unittest.main()
