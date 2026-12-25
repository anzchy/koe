#!/usr/bin/env python3
"""Preflight, persist, arm listener, send once, and verify observed activity."""
import argparse,contextlib,fcntl,hashlib,json,os
from pathlib import Path
import subprocess,sys,tempfile,time,uuid
from preflight import collect,validate_snapshot,invoke
class DispatchError(ValueError):pass

def atomic(path,value):
    fd,name=tempfile.mkstemp(prefix=".dispatch-",dir=path.parent)
    try:
        with os.fdopen(fd,"w") as out:
            os.fchmod(out.fileno(),0o600);json.dump(value,out,ensure_ascii=False);out.flush();os.fsync(out.fileno())
        os.replace(name,path)
    finally:
        if os.path.exists(name):os.unlink(name)
@contextlib.contextmanager
def action_lock(path):
    fd=os.open(path,os.O_CREAT|os.O_RDWR|getattr(os,"O_NOFOLLOW",0),0o600)
    with os.fdopen(fd,"a+") as out:fcntl.flock(out,fcntl.LOCK_EX);yield

def json_result(completed):
    if completed.returncode:raise DispatchError("command_failed")
    value=json.loads(completed.stdout)
    if "error" in value:raise DispatchError("herdr_failed")
    return value

def validate_payload(payload):
    for key in ("task_id","action_id","event_id","thread","marker","brief_file","pane","terminal","cwd","branch","head","write_set"):
        if key not in payload:raise DispatchError("payload_missing_"+key)
    from preflight import IDENT
    for key in ("task_id","action_id","event_id","marker"):
        if not IDENT.fullmatch(str(payload[key])):raise DispatchError("invalid_identifier")
    if str(uuid.UUID(payload["thread"]))!=payload["thread"]:raise DispatchError("invalid_thread")
    brief=Path(payload["brief_file"])
    if brief.is_symlink() or brief.suffix not in {".md",".txt"} or not brief.is_file() or brief.stat().st_size>65536:raise DispatchError("unsafe_brief")
    return brief.read_text(encoding="utf-8")

def execute_dispatch(payload,store,owner,*,run=invoke,which=None,clock=time.monotonic,sleep=time.sleep,dry_run=False):
    brief=validate_payload(payload)
    plan=dict(payload,session=payload.get("session","koe"))
    if plan.get("read_only") is True:
        subject=plan.get("subject",{})
        brief=("[read_only git_objects audit boundary] No writes, builds, device operations or permission answers. "
               "Read the fixed subject Git objects, not dirty working-tree contents. "
               "subject="+str(subject.get("cwd"))+" base="+str(subject.get("base"))+" head="+str(subject.get("head"))+"\n"+brief)
    kwargs={"run":run}
    if which is not None:kwargs["which"]=which
    snapshot=collect(plan,**kwargs);preflight=validate_snapshot(plan,snapshot)
    if dry_run:return dict(state="ready" if preflight["status"]=="ready" else "blocked",preflight=preflight)
    if store is None:raise DispatchError("durable_store_required")
    state=store.load();action=state["actions"].get(payload["action_id"])
    if not action or action["kind"] not in {"dispatch","audit"} or action["task_id"]!=payload["task_id"]:raise DispatchError("action_not_registered")
    if action["kind"]=="audit" and (payload.get("read_only") is not True or payload.get("write_set")!=[]):
        raise DispatchError("audit_requires_read_only_empty_writes")
    expected=dict(payload);expected.pop("action_id",None)
    actual=dict(action["payload"]);actual.pop("action_id",None)
    if actual!=expected:raise DispatchError("action_payload_changed")
    if action["status"]=="completed":return action["result"]
    if action["status"] in {"blocked","uncertain"}:return dict(state=action["status"],reason="reconciliation_required")
    root=Path(store.root);journal=root/("dispatch-"+payload["action_id"]+".json")
    with action_lock(root/("dispatch-"+payload["action_id"]+".lock")):
        state=store.load();action=state["actions"][payload["action_id"]]
        if action["status"]=="completed":return action["result"]
        if action["status"]=="pending":store.claim(payload["action_id"],owner)
        elif action["status"]!="running" or action["owner"]!=owner:raise DispatchError("action_not_owned")
        if journal.exists():
            prior=json.loads(journal.read_text())
            if prior["phase"] in {"sending","sent"}:
                proof=(action.get("result") or {}).get("evidence",{})
                expected_proof={"action_id":payload["action_id"],"kind":action["kind"],"outcome":"not_applied"}
                if not isinstance(proof,dict) or any(proof.get(k)!=v for k,v in expected_proof.items()) or proof.get("source") not in {"gh","herdr","git","codex"} or not proof.get("observed_at"):
                    return dict(state="uncertain",reason="prior_send_must_be_reconciled")
                atomic(journal,dict(phase="reconciled_not_applied",event=payload["event_id"]))
            if prior["phase"]=="started":
                result=prior.get("result",{})
                lease=action.get("lease_until")
                if (action["status"]!="running" or action.get("owner")!=owner
                        or type(lease) not in (int,float) or lease<=time.time()
                        or result.get("state")!="started" or result.get("event_id")!=payload["event_id"]
                        or result.get("task_id")!=payload["task_id"]):
                    return dict(state="uncertain",reason="started_journal_requires_live_owner_reconciliation")
                try:store.complete(payload["action_id"],owner,result)
                except ValueError:return dict(state="uncertain",reason="started_journal_owner_expired")
                return result
        if preflight["status"]!="ready":
            store.block(payload["action_id"],owner,"preflight_failed")
            return dict(state="blocked",preflight=preflight)
        atomic(journal,dict(phase="preflight",event=payload["event_id"],brief_sha256=hashlib.sha256(brief.encode()).hexdigest()))
        script=Path(__file__).with_name("listen.py")
        listener=[sys.executable,"-B",str(script),"start","--repo",payload.get("repo_path",payload["cwd"]),
                  "--event",payload["event_id"],"--task",payload["task_id"],"--thread",payload["thread"],
                  "--session",plan["session"],"--pane",payload["pane"],"--terminal",payload["terminal"],
                  "--cwd",payload["cwd"],"--branch",payload["branch"],"--marker",payload["marker"],
                  "--run-store",str(store.root)]
        try:
            armed=run(listener)
            registration=json.loads(armed.stdout) if armed.returncode==0 else {}
            if (not isinstance(registration,dict) or registration.get("event")!=payload["event_id"]
                    or registration.get("state") not in {"started","running"}):
                raise DispatchError("listener_registration_failed")
            second=validate_snapshot(plan,collect(plan,**kwargs))
            if second["status"]!="ready":raise DispatchError("pre_send_source_changed")
        except (OSError,ValueError,subprocess.SubprocessError):
            store.block(payload["action_id"],owner,"listener_or_presend_check_failed")
            return dict(state="blocked",reason="listener_or_presend_check_failed")
        atomic(journal,dict(phase="sending",event=payload["event_id"]))
        try:
            sent=run(["herdr","--session",plan["session"],"agent","prompt",payload["pane"],brief])
            value=json_result(sent)
            if value.get("result",{}).get("type")!="agent_prompted":raise DispatchError("prompt_not_acknowledged")
        except (OSError,ValueError,subprocess.SubprocessError):
            return dict(state="uncertain",reason="prompt_delivery_not_confirmed")
        atomic(journal,dict(phase="sent",event=payload["event_id"]))
        baseline=snapshot["agent"].get("completion_seq",0)
        deadline=clock()+5
        for _ in range(20):
            if clock()>=deadline:break
            try:
                latest=json_result(run(["herdr","--session",plan["session"],"agent","get",payload["pane"]]))["result"]["agent"]
                if latest.get("terminal_id")!=payload["terminal"] or latest.get("foreground_cwd")!=payload["cwd"]:return dict(state="uncertain",reason="source_identity_changed_after_send")
                observed=latest.get("agent_status")
                if observed=="working" or observed in {"done","idle"} and latest.get("completion_seq",0)>baseline:
                    result=dict(state="started",event_id=payload["event_id"],task_id=payload["task_id"])
                    atomic(journal,dict(phase="started",result=result))
                    store.complete(payload["action_id"],owner,result);return result
                if observed=="blocked":
                    store.block(payload["action_id"],owner,"agent_requires_attention")
                    return dict(state="blocked",reason="agent_requires_attention")
            except (OSError,ValueError,KeyError,subprocess.SubprocessError):pass
            sleep(0.25)
        return dict(state="uncertain",reason="start_not_observed_do_not_resend")

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--payload",type=Path,required=True);parser.add_argument("--store",type=Path)
    parser.add_argument("--owner",default="delegator");parser.add_argument("--dry-run",action="store_true")
    args=parser.parse_args()
    try:
        payload=json.loads(args.payload.read_text())
        if args.dry_run:store=None
        else:
            from runtime import RunStore
            if args.store is None:raise DispatchError("store_required")
            store=RunStore(args.store)
        result=execute_dispatch(payload,store,args.owner,dry_run=args.dry_run)
    except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError):
        result=dict(state="blocked",reason="dispatch_validation_failed")
    print(json.dumps(result,ensure_ascii=False,sort_keys=True))
    return 0 if result["state"] in {"ready","started"} else 1

if __name__=="__main__":raise SystemExit(main())
