#!/usr/bin/env python3
"""Preflight, persist, arm listener, send once, and verify observed activity."""
import argparse,contextlib,fcntl,hashlib,json,os,math,re
from pathlib import Path
import subprocess,sys,tempfile,time,uuid
from preflight import collect,validate_snapshot,invoke,validate_plan_schema
class DispatchError(ValueError):pass

def atomic(path,value):
    fd,name=tempfile.mkstemp(prefix=".dispatch-",dir=path.parent)
    try:
        with os.fdopen(fd,"w") as out:
            os.fchmod(out.fileno(),0o600);json.dump(value,out,ensure_ascii=False);out.flush();os.fsync(out.fileno())
        os.replace(name,path)
        directory_fd=os.open(path.parent,os.O_RDONLY|getattr(os,"O_DIRECTORY",0))
        try:os.fsync(directory_fd)
        finally:os.close(directory_fd)
    finally:
        if os.path.exists(name):os.unlink(name)
@contextlib.contextmanager
def action_lock(path):
    fd=os.open(path,os.O_CREAT|os.O_RDWR|getattr(os,"O_NOFOLLOW",0),0o600)
    with os.fdopen(fd,"a+") as out:fcntl.flock(out,fcntl.LOCK_EX);yield

def json_result(completed):
    if completed.returncode:raise DispatchError("command_failed")
    value=json.loads(completed.stdout)
    if not isinstance(value,dict) or "error" in value:raise DispatchError("herdr_failed")
    return value

def validate_payload(payload):
    """One schema gate shared by registration and execution; never leak type errors."""
    try:
        validate_plan_schema(payload)
        from preflight import IDENT
        for key in ("action_id","event_id","marker"):
            if not isinstance(payload.get(key),str) or not IDENT.fullmatch(payload[key]):raise DispatchError("invalid_"+key)
        if not isinstance(payload.get("thread"),str) or str(uuid.UUID(payload["thread"]))!=payload["thread"]:raise DispatchError("invalid_thread")
        if "origin_schedule" in payload and (not isinstance(payload["origin_schedule"],str) or not IDENT.fullmatch(payload["origin_schedule"])):raise DispatchError("invalid_origin_schedule")
        if "issue" in payload and (type(payload["issue"]) is not int or payload["issue"]<1):raise DispatchError("invalid_issue")
        name=payload.get("brief_file")
        if not isinstance(name,str) or not Path(name).is_absolute() or any(ord(c)<32 for c in name):raise DispatchError("invalid_brief_file")
        brief=Path(name)
        if brief.is_symlink() or brief.suffix not in {".md",".txt"}:raise DispatchError("unsafe_brief")
    except DispatchError:raise
    except (ValueError,TypeError,AttributeError,KeyError) as error:raise DispatchError("invalid_payload") from error
    try:
        fd=os.open(brief,os.O_RDONLY|getattr(os,"O_NOFOLLOW",0))
        with os.fdopen(fd,"r",encoding="utf-8") as source:
            import stat
            info=os.fstat(source.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size>65536:raise DispatchError("unsafe_brief")
            text=source.read(65537)
            if len(text)>65536:raise DispatchError("unsafe_brief")
            return text
    except DispatchError:raise
    except (OSError,UnicodeError) as error:raise DispatchError("brief_unavailable") from error


def completed_delivery(action,payload):
    result=action.get("result")
    if isinstance(result,dict) and result.get("state")=="started":return result
    return dict(state="started",delivery="already_completed",event_id=payload.get("event_id"),task_id=action["task_id"])


def bound_action(payload,store):
    from preflight import IDENT
    if not isinstance(payload,dict) or any(not isinstance(payload.get(k),str) or not IDENT.fullmatch(payload[k]) for k in ("action_id","task_id")):
        raise DispatchError("invalid_action_identity")
    state=store.load()
    action=state["actions"].get(payload["action_id"])
    if not action or action["kind"] not in {"dispatch","audit"} or action["task_id"]!=payload["task_id"]:raise DispatchError("action_not_registered")
    expected=dict(payload);expected.pop("action_id",None)
    actual=dict(action["payload"]);actual.pop("action_id",None)
    if actual!=expected:raise DispatchError("action_payload_changed")
    from preflight import delivery
    task=state.get("tasks",{}).get(payload["task_id"],{})
    scoped=state.get("scope",{}).get("delivery_policy") is not None
    audit=action["kind"]=="audit" and payload.get("read_only") is True
    if audit and (scoped or "subject_delivery" in payload or "subject_task_id" in payload):
        try:delivery.bind_task(state,payload["task_id"],payload,subject=True)
        except ValueError as error:raise DispatchError("subject_delivery_changed") from error
    elif scoped or task.get("delivery") is not None or "delivery" in payload:
        try:delivery.bind_task(state,payload["task_id"],payload)
        except ValueError as error:raise DispatchError("task_delivery_changed") from error
    return action


def presend_failure(payload,store,owner,reason):
    """Legacy malformed actions become replaceable, unless an intent may exist."""
    root=Path(store.root);journal=root/("dispatch-"+payload["action_id"]+".json")
    with action_lock(root/("dispatch-"+payload["action_id"]+".lock")):
        action=bound_action(payload,store)
        if action["status"]=="completed":return completed_delivery(action,payload)
        if action["status"] in {"blocked","uncertain"}:return dict(state=action["status"],reason="reconciliation_required")
        try:
            prior=json.loads(journal.read_text()) if journal.exists() else {}
            if not isinstance(prior,dict) or prior.get("phase") not in {None,"preflight"}:return dict(state="uncertain",reason="prior_send_must_be_reconciled")
        except (OSError,ValueError,TypeError):return dict(state="uncertain",reason="journal_requires_reconciliation")
        if action["status"]=="pending":action=store.claim(payload["action_id"],owner)
        elif action["status"]!="running" or action.get("owner")!=owner:raise DispatchError("action_not_owned")
        store.block(payload["action_id"],owner,reason)
        return dict(state="blocked",reason=reason)


def execute_dispatch(payload,store,owner,*,run=invoke,which=None,clock=time.monotonic,sleep=time.sleep,dry_run=False):
    if not dry_run or store is not None:
        if store is None:raise DispatchError("durable_store_required")
        action=bound_action(payload,store)
        if action["status"]=="completed":return completed_delivery(action,payload)
        if action["status"] in {"blocked","uncertain"}:return dict(state=action["status"],reason="reconciliation_required")
    try:
        brief=validate_payload(payload)
        if store is not None and action["kind"]=="audit" and (payload.get("read_only") is not True or payload.get("write_set")!=[]):
            raise DispatchError("invalid_audit_mode")
    except DispatchError as error:
        if dry_run:raise
        return presend_failure(payload,store,owner,"brief_unavailable" if str(error)=="brief_unavailable" else "invalid_payload")
    plan=dict(payload,session=payload.get("session","koe"))
    task_context=None
    if store is not None:
        state=store.load()
        if "tasks" in state and payload["task_id"] in state["tasks"]:
            # Never take intent from a caller's new snapshot. Already compared in
            # bound_action; historical exact exceptions are projected by collector.
            if plan.get("read_only") is True and plan.get("subject_task_id"):
                task=state["tasks"].get(plan["subject_task_id"],{})
                if task.get("delivery") is not None:plan["subject_delivery"]=task["delivery"]
                else:plan.pop("subject_delivery",None)
            else:
                task=state["tasks"][payload["task_id"]]
                if task.get("delivery") is not None:plan["delivery"]=task["delivery"]
            selected=plan.get("subject_task_id") if plan.get("read_only") is True else payload["task_id"]
            if selected:task_context=(state,selected)
            plan["repository"]=state.get("scope",{}).get("repo", "anzchy/koe")
    if plan.get("read_only") is True:
        subject=plan["subject"]
        brief=("[read_only git_objects audit boundary] No writes, builds, device operations or permission answers. "
               "Read the fixed subject Git objects, not dirty working-tree contents. "
               "subject="+subject["cwd"]+" base="+subject["base"]+" head="+subject["head"]+"\n"+brief)
    kwargs={"run":run}
    if task_context is not None:kwargs["task_context"]=task_context
    if which is not None:kwargs["which"]=which
    try:snapshot=collect(plan,**kwargs);preflight=validate_snapshot(plan,snapshot)
    except (OSError,ValueError,TypeError,AttributeError,KeyError,subprocess.SubprocessError) as error:
        if dry_run:raise DispatchError("preflight_collection_failed") from error
        return presend_failure(payload,store,owner,"preflight_collection_failed")
    if dry_run:return dict(state="ready" if preflight["status"]=="ready" else "blocked",preflight=preflight)
    try:return _execute_prepared(payload,store,owner,brief,plan,kwargs,snapshot,preflight,run,clock,sleep)
    except DispatchError:raise
    except (OSError,ValueError,TypeError,AttributeError,KeyError,subprocess.SubprocessError):
        return presend_failure(payload,store,owner,"preflight_collection_failed")


def replay_allowed(action,permit,prior):
    if not isinstance(permit,dict):return False
    old,new=prior.get("attempt_number"),action.get("attempt_number")
    if type(old) is not int or type(new) is not int or old<1 or old>=new:return False
    # A claim can crash before writing a send intent. Its fresh read-back still
    # binds the immediately previous lease, while the on-disk intent is older.
    previous=new-1
    definition=hashlib.sha256(json.dumps(action.get("definition"),sort_keys=True,separators=(",",":"),ensure_ascii=False).encode()).hexdigest()
    if (action.get("definition_sha256")!=definition or permit.get("action_id")!=action["id"]
            or permit.get("definition_sha256")!=definition or permit.get("from_attempt")!=previous
            or permit.get("for_attempt")!=new):return False
    proof=permit.get("evidence",{})
    expected={"action_id":action["id"],"kind":action["kind"],"outcome":"not_applied",
              "attempt_number":previous,"definition_sha256":definition}
    if not isinstance(proof,dict) or any(proof.get(k)!=v for k,v in expected.items()):return False
    observed=proof.get("observed_at");sent=prior.get("send_started_at")
    return (proof.get("source") in {"gh","herdr","git","codex"}
        and type(observed) in (int,float) and math.isfinite(observed)
        and type(sent) in (int,float) and math.isfinite(sent) and observed>=sent)

def _execute_prepared(payload,store,owner,brief,plan,kwargs,snapshot,preflight,run,clock,sleep):
    root=Path(store.root);journal=root/("dispatch-"+payload["action_id"]+".json")
    with action_lock(root/("dispatch-"+payload["action_id"]+".lock")):
        state=store.load();action=state["actions"][payload["action_id"]]
        if action["status"]=="completed":return completed_delivery(action,payload)
        claimed_here=action["status"]=="pending"
        permit=None
        if claimed_here:
            action=store.claim(payload["action_id"],owner)
            permit=action.get("attempt_authorization")
        elif action["status"]!="running" or action["owner"]!=owner:raise DispatchError("action_not_owned")
        prior={}
        if journal.exists():
            prior=json.loads(journal.read_text())
            if prior["phase"] in {"sending","sent"}:
                if not claimed_here or not replay_allowed(action,permit,prior):
                    return dict(state="uncertain",reason="prior_send_must_be_reconciled")
            if prior["phase"]=="started":
                result=prior.get("result",{})
                lease=action.get("lease_until")
                if (claimed_here or action["status"]!="running" or action.get("owner")!=owner
                        or type(lease) not in (int,float) or lease<=time.time()
                        or result.get("state")!="started" or result.get("event_id")!=payload["event_id"]
                        or result.get("task_id")!=payload["task_id"]):
                    return dict(state="uncertain",reason="started_journal_requires_live_owner_reconciliation")
                try:store.complete(payload["action_id"],owner,result)
                except ValueError:return dict(state="uncertain",reason="started_journal_owner_expired")
                return result
        if preflight["status"]!="ready":
            if prior.get("phase") in {"sending","sent"}:
                return dict(state="uncertain",reason="reconciled_send_preflight_failed_new_readback_required",preflight=preflight)
            store.block(payload["action_id"],owner,"preflight_failed")
            return dict(state="blocked",preflight=preflight)
        if prior.get("phase") not in {"sending","sent"}:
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
        except (OSError,ValueError,TypeError,AttributeError,KeyError,subprocess.SubprocessError):
            if prior.get("phase") in {"sending","sent"}:
                return dict(state="uncertain",reason="reconciled_send_presend_failed_new_readback_required")
            store.block(payload["action_id"],owner,"listener_or_presend_check_failed")
            return dict(state="blocked",reason="listener_or_presend_check_failed")
        # This atomic intent consumes the current claim's replay permission.
        # A crash on either side requires new reconciliation, never a reset.
        intent=dict(phase="sending",event=payload["event_id"],attempt_number=action.get("attempt_number"),
                    send_started_at=time.time(),owner=owner)
        atomic(journal,intent)
        try:
            sent=run(["herdr","--session",plan["session"],"agent","prompt",payload["pane"],brief])
            value=json_result(sent)
            if value.get("result",{}).get("type")!="agent_prompted":raise DispatchError("prompt_not_acknowledged")
        except (OSError,ValueError,TypeError,AttributeError,KeyError,subprocess.SubprocessError):
            return dict(state="uncertain",reason="prompt_delivery_not_confirmed")
        atomic(journal,dict(intent,phase="sent"))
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
                    atomic(journal,dict(intent,phase="started",result=result))
                    store.complete(payload["action_id"],owner,result);return result
                if observed=="blocked":
                    store.block(payload["action_id"],owner,"agent_requires_attention")
                    return dict(state="blocked",reason="agent_requires_attention")
            except (OSError,ValueError,TypeError,AttributeError,KeyError,subprocess.SubprocessError):pass
            sleep(0.25)
        return dict(state="uncertain",reason="start_not_observed_do_not_resend")

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--payload",type=Path,required=True);parser.add_argument("--store",type=Path)
    parser.add_argument("--owner",default="delegator");parser.add_argument("--dry-run",action="store_true")
    args=parser.parse_args()
    try:
        payload=json.loads(args.payload.read_text())
        if args.store is not None:
            from runtime import RunStore
            store=RunStore(args.store)
        elif args.dry_run:store=None
        else:raise DispatchError("store_required")
        result=execute_dispatch(payload,store,args.owner,dry_run=args.dry_run)
    except (OSError,ValueError,KeyError,TypeError,AttributeError,subprocess.SubprocessError):
        result=dict(state="blocked",reason="dispatch_validation_failed")
    print(json.dumps(result,ensure_ascii=False,sort_keys=True))
    return 0 if result["state"] in {"ready","started"} else 1

if __name__=="__main__":raise SystemExit(main())
