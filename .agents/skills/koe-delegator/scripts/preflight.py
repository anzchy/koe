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

SHA = re.compile(r"^[0-9a-f]{40}$")
IDENT = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")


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
    issues.extend(snapshot.get("collection_issues",[]))
    return dict(schema=1,task_id=plan.get("task_id"),status="blocked" if issues else "ready",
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


def collect(plan, run=invoke, which=shutil.which):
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


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--plan",type=Path,required=True)
    args=p.parse_args()
    try:
        plan=json.loads(args.plan.read_text())
        result=validate_snapshot(plan,collect(plan))
    except (OSError,ValueError,TypeError,KeyError):
        result=dict(schema=1,status="blocked",issues=["invalid_or_unreadable_plan"])
    print(json.dumps(result,ensure_ascii=False,sort_keys=True))
    return 0 if result["status"]=="ready" else 1


if __name__=="__main__":raise SystemExit(main())
