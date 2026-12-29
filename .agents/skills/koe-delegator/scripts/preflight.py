#!/usr/bin/env python3
"""Read-only dispatch preflight. Collection failures always block dispatch."""
import argparse
import fnmatch
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "tools/ci"))
import delivery_policy as delivery

SHA = re.compile(r"^[0-9a-f]{40}$")
IDENT = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


class PlanSchemaError(ValueError):pass

def validate_plan_schema(plan):
    """Validate every collector input before invoking tools or iterating values."""
    def fail(key):raise PlanSchemaError("invalid_"+key)
    def text(value,key):
        if not isinstance(value,str) or not value or any(ord(c)<32 for c in value):fail(key)
    def ident(value,key):
        text(value,key)
        if not IDENT.fullmatch(value):fail(key)
    def absolute(value,key):
        text(value,key)
        if not Path(value).is_absolute():fail(key)
    def branch(value,key):
        text(value,key)
        if (value in {"HEAD","@"} or value.startswith("-") or any(c.isspace() for c in value)
            or any(t in value for t in ("..","@{","//","~","^",":","?","*","[","\\"))
            or value.endswith(("/",".",".lock")) or any(p.startswith(".") for p in value.split("/"))):fail(key)
    if not isinstance(plan,dict):fail("plan")
    if "_delivery_context" in plan:fail("delivery_context")
    for key in ("task_id","pane","terminal","cwd","branch","head","write_set"):
        if key not in plan:fail(key)
    ident(plan["task_id"],"task_id")
    for key,pattern in (("pane",r"w[0-9]+:p[0-9A-Za-z]+"),("terminal",r"term_[A-Za-z0-9_]+")):
        text(plan[key],key)
        if not re.fullmatch(pattern,plan[key]):fail(key)
    absolute(plan["cwd"],"cwd");branch(plan["branch"],"branch")
    text(plan["head"],"head")
    if not SHA.fullmatch(plan["head"]):fail("head")
    if "session" in plan:ident(plan["session"],"session")
    for key in ("read_only","requires_app_build"):
        if key in plan and type(plan[key]) is not bool:fail(key)
    for key in ("write_set","shared_files","allowed_dirty","required_tools","required_products"):
        if key not in plan:continue
        if not isinstance(plan[key],list):fail(key)
        for value in plan[key]:
            text(value,key)
            if key in {"write_set","shared_files","allowed_dirty"} and not safe_path(value):fail(key)
    for key in ("owners","other_writes"):
        if key not in plan:continue
        if not isinstance(plan[key],dict):fail(key)
        for name,values in plan[key].items():
            text(name,key)
            if key=="owners" and not safe_path(name):fail(key)
            if key=="other_writes":ident(name,key)
            if not isinstance(values,list):fail(key)
            for value in values:
                text(value,key)
                if key=="owners":ident(value,key)
                elif not safe_path(value):fail(key)
    if "build_executor" in plan and (not isinstance(plan["build_executor"],str) or plan["build_executor"] not in {"delegator","implementor"}):fail("build_executor")
    if "repo_path" in plan:absolute(plan["repo_path"],"repo_path")
    if "repository" in plan:text(plan["repository"],"repository")
    if "read_strategy" in plan and plan["read_strategy"]!="git_objects":fail("read_strategy")
    if "subject" in plan:
        subject=plan["subject"]
        if not isinstance(subject,dict):fail("subject")
        absolute(subject.get("cwd"),"subject_cwd")
        for key in ("base","head"):
            text(subject.get(key),"subject_"+key)
            if not SHA.fullmatch(subject[key]):fail("subject_"+key)
        if "branch" in subject:branch(subject["branch"],"subject_branch")
    for key in ("delivery", "subject_delivery"):
        if key in plan and not delivery.valid_registration(plan[key]):fail(key)
    if "subject_task_id" in plan:ident(plan["subject_task_id"],"subject_task_id")
    if plan.get("read_only") is True:
        if plan["write_set"] or plan.get("read_strategy")!="git_objects" or "subject" not in plan:fail("read_only")
    elif not plan["write_set"]:fail("write_set")
    return plan


def safe_path(value):
    return (isinstance(value,str) and bool(value) and not PurePosixPath(value).is_absolute()
            and ".." not in PurePosixPath(value).parts and ".git" not in PurePosixPath(value).parts
            and not any(p==".env" or p.startswith(".env.") for p in PurePosixPath(value).parts))


def in_scope(path, patterns):
    return any(fnmatch.fnmatchcase(path,p) or path.startswith(p.rstrip("/")+"/") for p in patterns)


def needs_app_build(plan):
    if plan.get("read_only") is True:return False
    return bool(plan.get("requires_app_build")) or any(
        isinstance(p,str) and p.startswith("apps/apple/") and
        (p.endswith((".swift",".plist",".yml",".yaml")) or "*" in p)
        for p in plan.get("write_set",[]) if isinstance(plan.get("write_set"),list))

def ownership_issues(plan):
    issues=[]
    if not isinstance(plan.get("write_set"),list) or not isinstance(plan.get("owners",{}),dict) or not isinstance(plan.get("shared_files",[]),list) or not isinstance(plan.get("other_writes",{}),dict):
        return ["invalid_ownership_plan"]
    if plan.get("read_only") is True and plan["write_set"]==[]:return []
    shared=set(plan.get("shared_files",[]))
    for path in plan.get("write_set",[]):
        if not safe_path(path):issues.append("unsafe_write_path");continue
        if PurePosixPath(path).name in {"Package.swift","project.yml","Info.plist"} or path.startswith(".github/"):
            shared.add(path)
    for path in sorted(shared):
        if not safe_path(path):issues.append("unsafe_shared_path");continue
        owners=plan.get("owners",{}).get(path,[])
        if not isinstance(owners,list) or len(owners)!=1 or not isinstance(owners[0],str) or not owners[0]:
            issues.append("shared_file_requires_single_owner:"+path)
        elif path in plan.get("write_set",[]) and owners[0]!=plan.get("task_id"):
            issues.append("shared_write_owned_by_other:"+path)
    for task,paths in plan.get("other_writes",{}).items():
        for path in plan.get("write_set",[]):
            a=path.split("*",1)[0].rstrip("/")
            for other in paths:
                b=other.split("*",1)[0].rstrip("/")
                if in_scope(path,[other]) or in_scope(other,[path]) or (a and b and (a.startswith(b+"/") or b.startswith(a+"/"))):
                    issues.append("overlapping_write_set:"+str(task))
    return issues


def validate_snapshot(plan, snapshot):
    try:validate_plan_schema(plan)
    except PlanSchemaError as error:return dict(schema=1,status="blocked",phase="dispatch",assurance="root_work",issues=[str(error)])
    issues=ownership_issues(plan)
    required=("task_id","pane","terminal","cwd","branch","head","write_set")
    if any(k not in plan for k in required) or not IDENT.fullmatch(str(plan.get("task_id",""))):
        issues.append("invalid_plan")
    if not SHA.fullmatch(str(plan.get("head",""))):issues.append("invalid_head")
    read_only=plan.get("read_only") is True
    if "read_only" in plan and type(plan["read_only"]) is not bool:issues.append("invalid_read_only")
    if read_only:
        if plan.get("write_set")!=[]:issues.append("read_only_has_writes")
        if plan.get("read_strategy")!="git_objects":issues.append("read_only_requires_git_objects")
        subject=plan.get("subject",{})
        observed=snapshot.get("subject",{})
        if (not isinstance(subject,dict) or not isinstance(subject.get("cwd"),str)
                or not Path(subject["cwd"]).is_absolute()
                or not all(SHA.fullmatch(str(subject.get(k,""))) for k in ("base","head"))):
            issues.append("invalid_audit_subject")
        elif (observed.get("cwd")!=str(Path(subject["cwd"]).resolve())
                or any(observed.get(k)!=subject[k] for k in ("base","head"))
                or any(observed.get(k) is not True for k in ("base_exists","head_exists","is_ancestor"))):
            issues.append("audit_subject_objects_unavailable")
    elif not isinstance(plan.get("write_set"),list) or not plan.get("write_set"):
        issues.append("empty_write_set")
    agent=snapshot.get("agent",{});git=snapshot.get("git",{})
    for actual,expected,label in [
        (agent.get("pane_id"),plan.get("pane"),"pane"),
        (agent.get("terminal_id"),plan.get("terminal"),"terminal"),
        (agent.get("foreground_cwd"),plan.get("cwd"),"cwd"),
        (git.get("root"),plan.get("cwd"),"checkout"),
        (git.get("branch"),plan.get("branch"),"branch"),
        (git.get("head"),plan.get("head"),"head")]:
        if actual!=expected:issues.append(label+"_mismatch")
    if agent.get("agent_status") not in {"idle","done"}:
        issues.append("agent_not_ready")
    dirty=git.get("dirty",[])
    if not isinstance(dirty,list):issues.append("invalid_dirty_snapshot")
    elif not read_only and any(not in_scope(p,plan.get("allowed_dirty",[])) for p in dirty):
        issues.append("unapproved_dirty_files")
    for tool in plan.get("required_tools",[]):
        if snapshot.get("tools",{}).get(tool) is not True:issues.append("missing_tool:"+tool)
    for package in ([] if read_only else snapshot.get("packages",[])):
        if package.get("missing"):issues.append("missing_package_dependency:"+package["path"])
        if package.get("error"):issues.append("package_check_unavailable:"+package["path"])
    if needs_app_build(plan):
        caps=snapshot.get("capabilities",{})
        # A declared delegated builder routes work to a separate authorized build
        # step. It does not mark this implementor as having built the app.
        if caps.get("app_build")!="verified" and plan.get("build_executor")!="delegator":
            issues.append("app_build_capability_unverified")
        if plan.get("build_executor")=="delegator" and not all(snapshot.get("tools",{}).get(t) for t in ("xcodegen","xcodebuild","swift")):
            issues.append("delegated_build_tools_missing")
    pending_sync=False;published_source_head=None
    registration = (plan.get("subject_delivery") if read_only else plan.get("delivery"))
    registration = registration or snapshot.get("resolved_delivery")
    if registration is not None:
        facts = snapshot.get("subject_delivery_facts" if read_only else "delivery_facts", {})
        # Standalone pure validation can preview short rules without granting any
        # accepted exceptions. The real collector must load the accepted Git blob.
        accepted = snapshot.get("accepted_delivery_policy", dict(
            schema=1,version=1,repository=delivery.REPOSITORY,legacy=[]))
        decision = delivery.evaluate(registration, facts, accepted, phase="dispatch",
            continuation_verified=snapshot.get("delivery_continuation_verified") is True,
            use_local_head=not read_only)
        pending_sync=decision.get("pending_sync",False)
        published_source_head=(facts.get("pr") or {}).get("head_sha")
        if not read_only and snapshot.get("delivery_continuation_verified") is True:
            if isinstance(dirty,list) and any(not in_scope(path,plan["write_set"]) for path in dirty):
                issues.append("repair_dirty_outside_write_set")
        issues.extend(decision["issues"])
        source = plan["subject"]["head"] if read_only else plan["head"]
        actual = ((facts.get("source_head") or (facts.get("pr") or {}).get("head_sha")) if read_only
                  else facts.get("local_head",facts.get("source_head") or (facts.get("pr") or {}).get("head_sha")))
        if actual != source:issues.append("delivery_source_mismatch")
    elif plan.get("delivery") is not None or plan.get("subject_delivery") is not None:
        issues.append("delivery_registration_required")
    issues.extend(snapshot.get("collection_issues",[]))
    return dict(schema=1,task_id=plan.get("task_id"),status="blocked" if issues else "ready",
                phase="dispatch",assurance="root_work",pending_sync=pending_sync,
                local_head=git.get("head"),published_source_head=published_source_head,
                issues=sorted(set(issues)),build_executor=plan.get("build_executor"),
                source_head=git.get("head"),read_only=read_only,
                preserved_dirty_count=len(dirty) if read_only and isinstance(dirty,list) else 0)


def invoke(argv, **kwargs):
    return subprocess.run(argv,text=True,capture_output=True,timeout=30,check=False,**kwargs)


def package_requirements(repo):
    """Validate imported product names against the real local package manifest."""
    reports=[]
    def safe_source(path):
        return not any(p.is_symlink() for p in [path,*path.parents] if p!=repo and repo in p.parents) and repo.resolve() in path.resolve().parents
    probe=repo/"apps/apple/KoeProbe"
    if not (probe/"Package.swift").is_file():return reports
    if not safe_source(probe/"Package.swift"):
        return [dict(path="apps/apple/KoeProbe/Package.swift",error="unsafe_source")]
    manifest=(probe/"Package.swift").read_text()
    imported=set()
    for base in (probe/"Core",probe/"App"):
        if base.exists():
            for source in base.rglob("*.swift"):
                if not safe_source(source):raise ValueError("unsafe_package_source")
                imported.update(re.findall(r"(?m)^import\s+(Koe[A-Za-z0-9_]+)\s*$",source.read_text()))
    imported.discard("KoeProbeCore")
    declared=set(re.findall(r'\.product\(\s*name:\s*"([^"]+)"',manifest))
    # App imports can also be supplied by project package product dependencies.
    project=repo/"apps/apple/project.yml"
    if project.is_file() and not safe_source(project):raise ValueError("unsafe_project_source")
    if project.is_file():declared.update(re.findall(r"product:\s*(Koe[A-Za-z0-9_]+)",project.read_text()))
    reports.append(dict(path="apps/apple/KoeProbe/Package.swift",missing=sorted(imported-declared),declared=sorted(declared)))
    return reports


def collect(plan, run=invoke, which=shutil.which, *, task_context=None):
    validate_plan_schema(plan)
    repo=Path(plan["cwd"]).resolve()
    snap=dict(agent={},git={},tools={},packages=[],capabilities={},collection_issues=[])
    env=dict(os.environ,GIT_OPTIONAL_LOCKS="0")
    def git(*args):
        completed=run(["git","-C",str(repo),*args],env=env)
        if completed.returncode:raise ValueError("git_query_failed")
        return completed.stdout
    try:
        result=run(["herdr","--session",plan.get("session","koe"),"agent","get",plan["pane"]])
        if result.returncode:raise ValueError("herdr_query_failed")
        snap["agent"]=json.loads(result.stdout)["result"]["agent"]
        snap["git"]=dict(root=git("rev-parse","--show-toplevel").strip(),
                         head=git("rev-parse","HEAD").strip(),branch=git("branch","--show-current").strip(),
                         dirty=[line[3:] for line in git("status","--porcelain=v1","--untracked-files=all").splitlines()])
    except (OSError,ValueError,KeyError,subprocess.SubprocessError):
        snap["collection_issues"].append("source_snapshot_unavailable")
    needed=set(plan.get("required_tools",[]))
    if needs_app_build(plan):needed.update(("swift","xcodegen","xcodebuild"))
    snap["tools"]={tool:which(tool) is not None for tool in needed}
    if "delivery" in plan or "subject_delivery" in plan or task_context is not None:
        collect_delivery(plan, snap, run, task_context)
    if plan.get("read_only") is True:
        subject=plan.get("subject",{})
        try:
            target=Path(subject["cwd"]).resolve()
            base,head=subject["base"],subject["head"]
            if not all(SHA.fullmatch(str(v)) for v in (base,head)):raise ValueError("invalid_objects")
            def query(*argv):
                return run(["git","-C",str(target),*argv],env=env).returncode==0
            snap["subject"]=dict(cwd=str(target),base=base,head=head,
                base_exists=query("cat-file","-e",base+"^{commit}"),
                head_exists=query("cat-file","-e",head+"^{commit}"),
                is_ancestor=query("merge-base","--is-ancestor",base,head))
        except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError):
            snap["collection_issues"].append("audit_subject_unavailable")
        snap["capabilities"]["app_build"]="not_required_read_only"
        return snap
    try:
        snap["packages"]=package_requirements(repo)
        products=plan.get("required_products",[])
        if not isinstance(products,list) or not all(isinstance(p,str) for p in products):raise ValueError("invalid_products")
        if products:
            if not snap["packages"]:snap["packages"]=[dict(path="apps/apple/KoeProbe/Package.swift",missing=products)]
            else:
                for package in snap["packages"]:
                    package["missing"]=sorted(set(package.get("missing",[])) | (set(products)-set(package.get("declared",[]))))
    except (OSError,ValueError,UnicodeError):snap["collection_issues"].append("package_snapshot_unavailable")
    # Never infer the agent's sandbox policy from the parent process environment.
    snap["capabilities"]["app_build"]="unverified"
    return snap


def collect_delivery(plan, snapshot, run, task_context=None):
    read_only=plan.get("read_only") is True
    registration=plan.get("subject_delivery") if read_only else plan.get("delivery")
    context=task_context
    cwd=plan["subject"]["cwd"] if read_only else plan["cwd"]
    head=plan["subject"]["head"] if read_only else plan["head"]
    branch=(registration or {}).get("ticket_branch", plan.get("branch"))
    try:
        adapter=delivery.GitHubQuery(cwd,plan.get("repository",delivery.REPOSITORY),
            branch=branch,head=head,pr=plan.get("pr"),registration=registration,run=run)
        live=adapter("default_ref",adapter.repository)
        trusted=delivery.accepted_from_git(cwd,live["sha"],run=run)
        if trusted["status"]!="pass":raise ValueError()
        verified=False
        if context is not None:
            state,task_id=context
            resolved=delivery.resolve_registration(state,task_id,trusted["policy"],live)
            if resolved is None or (registration is not None and registration!=resolved):raise ValueError()
            registration=resolved
            verified=delivery.text(resolved.get("continuation_of"))
            adapter.registration=registration
            adapter.branch=registration["ticket_branch"]
            adapter.head=head
        if registration is None:raise ValueError()
        adapter.accepted=trusted["policy"]
        gathered=delivery.collect(adapter.repository,query=adapter)
        if gathered["status"]!="pass":raise ValueError()
        snapshot["subject_delivery_facts" if read_only else "delivery_facts"]=gathered["facts"]
        snapshot["accepted_delivery_policy"]=trusted["policy"]
        snapshot["resolved_delivery"]=registration
        snapshot["delivery_continuation_verified"]=verified
        snapshot["accepted_delivery_commit"]=trusted["accepted_commit"]
    except (OSError,ValueError,KeyError,TypeError,AttributeError,subprocess.SubprocessError):
        snapshot["collection_issues"].append("delivery_collection_unavailable")


def register_plan(payload, store, *, run=invoke):
    state=store.load();metadata=payload["metadata"];source=metadata["source"]
    adapter=delivery.GitHubQuery(source["cwd"],state["scope"]["repo"],branch=source["branch"],
        head=metadata["head"],pr=metadata.get("pr"),run=run)
    live=adapter("default_ref",adapter.repository)
    trusted=delivery.accepted_from_git(source["cwd"],live["sha"],run=run)
    if trusted["status"]!="pass":return delivery.at_phase(trusted,"register")
    adapter.accepted=trusted["policy"]
    result=delivery.plan_task(store,payload["task_id"],metadata,query=adapter,
        accepted=trusted["policy"],predecessor=payload.get("predecessor"))
    result["accepted_commit"]=trusted["accepted_commit"]
    result["policy_sha256"]=trusted["policy_sha256"]
    return result


def main():
    p=argparse.ArgumentParser(description=__doc__)
    group=p.add_mutually_exclusive_group(required=True)
    group.add_argument("--plan",type=Path)
    group.add_argument("--register",type=Path)
    p.add_argument("--store",type=Path)
    args=p.parse_args()
    try:
        if args.register:
            from runtime import RunStore
            if args.store is None:raise ValueError()
            result=register_plan(json.loads(args.register.read_text()),RunStore(args.store))
        else:
            plan=json.loads(args.plan.read_text())
            context=None
            if args.store is not None:
                from runtime import RunStore
                state=RunStore(args.store).load()
                selected=plan.get("subject_task_id") if plan.get("read_only") is True else plan.get("task_id")
                context=(state,selected)
            result=validate_snapshot(plan,collect(plan,task_context=context))
    except (OSError,ValueError,TypeError,KeyError,AttributeError,subprocess.SubprocessError):
        result=delivery.receipt("blocked",["invalid_or_unreadable_plan"],"root_work",phase="register" if args.register else "dispatch")
    print(json.dumps(result,ensure_ascii=False,sort_keys=True))
    return 0 if result["status"] in {"ready","pass"} else 1


if __name__=="__main__":raise SystemExit(main())
