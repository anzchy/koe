#!/usr/bin/env python3
"""Run checks in a real checkout. Never launch an app or operate devices."""
import argparse,json,os,re,shutil,subprocess,sys,tempfile,time,plistlib,hashlib,uuid,stat
from pathlib import Path
from preflight import package_requirements
sys.path.insert(0,str(Path(__file__).resolve().parents[4]/"tools/ci"))
from prepare_pr46_host import build_host as build_pr46_host, applicable as pr46_applicable, HostPreparationFailure
from verify_swift_execution import verify_execution
from native_package_graph import native_requires_grdb,verify_native_lock
from verify_package_locks import production_packages,verify_production_locks,verify_lock,uses_store,swift_summary,PackageLockFailure

# Text carried by every demo recording; a Release app must not contain it.
DEMO_MARKER=b"koe-demo-content-synthetic-only"
# The Debug-only launch option for trying the real keychain.
KEYCHAIN_CHECK_OPTION=b"--keychain-check="

def command(name,argv,count=None):return dict(name=name,argv=argv,count=count)

def plan_checks(repo,profile="auto",python=sys.executable,tools=None):
    repo=Path(repo).resolve()
    tools=tools if tools is not None else {n:shutil.which(n) for n in ("swift","xcrun","xcodegen","xcodebuild")}
    skill=repo/".agents/skills/koe-delegator/scripts"
    out=dict(schema=1,profile=profile,repo=str(repo),status="ready",issues=[],checks=[],apple="not_applicable")
    if profile in ("skills","auto"):
        if not (skill/"test_listener.py").is_file():out["issues"].append("skill_tests_missing")
        else:out["checks"].append(command("delegator-tests",[python,"-B","-m","unittest","discover","-s",str(skill),"-p","test_*.py"],"python"))
    if profile=="apple" or profile=="auto" and (repo/"apps/apple").is_dir():
        out["apple"]="applicable"
        for path in ("apps/apple/KoeKit/Package.swift","apps/apple/KoeProbe/Package.swift","apps/apple/KoeCLI/Package.swift","apps/apple/project.yml","contracts/p0/v1/receive.json"):
            if not (repo/path).is_file():out["issues"].append("required_source_missing:"+path)
            elif (repo/path).is_symlink():out["issues"].append("source_symlink_not_allowed:"+path)
        koe_app=(repo/"apps/apple/KoeApp").exists()
        manifest=repo/"apps/apple/KoeApp/Package.swift"
        if koe_app and (manifest.is_symlink() or not manifest.is_file()):out["issues"].append("required_source_missing:apps/apple/KoeApp/Package.swift")
        for tool in ("swift","xcrun","xcodegen","xcodebuild"):
            if not tools.get(tool):out["issues"].append("missing_tool:"+tool)
        for item in package_requirements(repo):
            if item.get("missing"):out["issues"].append("missing_package_dependency:"+item["path"])
            if item.get("error"):out["issues"].append("unsafe_package_source:"+item["path"])
        out["checks"].extend([
            command("cli-replay",["INTERNAL_CLI_REPLAY"],"replay"),
            dict(command("koekit-tests",["swift","test","--package-path","apps/apple/KoeKit","--disable-automatic-resolution","-Xswiftc","-strict-concurrency=complete"],"swift"),required_domains=["KoeStoreTests","KoeKitTests"] if (repo/"apps/apple/KoeKit/Package.swift").is_file() and not (repo/"apps/apple/KoeKit/Package.swift").is_symlink() and uses_store(repo) else ["KoeKitTests"]),
            dict(command("cli-tests",["swift","test","--package-path","apps/apple/KoeCLI","--disable-automatic-resolution","-Xswiftc","-strict-concurrency=complete"],"swift"),required_domains=["KoeCLITests"]),
            command("probe-tests",["swift","test","--package-path","apps/apple/KoeProbe","--disable-automatic-resolution","-Xswiftc","-strict-concurrency=complete"],"swift"),
            command("ios-shared-build",["INTERNAL_IOS_BUILD"]),command("native-app-build",["INTERNAL_APP_BUILD"])])
        if koe_app:
            out["checks"].append(dict(command("koe-app-tests",["swift","test","--package-path","apps/apple/KoeApp","--disable-automatic-resolution","-Xswiftc","-strict-concurrency=complete"],"swift"),required_domains=["KoeAppTests"]))
        for name,file in (("contracts","check_contracts.py"),("command-safety","command_guard.py"),("credentials","credential_guard.py"),("swift-credentials","swift_credential_guard.py")):
            if (repo/"tools/ci"/file).is_file():out["checks"].append(command(name,[python,"-B",str(repo/"tools/ci"/file)]))
        if (repo/"tests").is_dir():out["checks"].append(command("python-regressions",[python,"-B","-m","unittest","discover","-s","tests"],"python"))
    if out["issues"]:out["status"]="blocked"
    return out

def invoke(argv,*,cwd,timeout=900,env=None):
    return subprocess.run(argv,cwd=cwd,text=True,capture_output=True,timeout=timeout,env=env,check=False)

def checked_count(kind,output,expected_products=None):
    if kind=="swift":
        return swift_summary(output,expected_products)["passed"]
    if kind=="python":
        match=re.search(r"Ran (\d+) tests? in",output)
        return bool(match) and int(match.group(1))>0 and not re.search(r"\bskipped=[1-9]",output)
    if kind=="replay":
        match=re.search(r"Lists: (\d+)/(\d+) matched\.",output)
        return bool(match) and int(match.group(1))==int(match.group(2))>0
    return True

def counts(kind,output):
    if kind=="swift":
        summary=swift_summary(output)
        return summary["executed"],summary["skipped"]
    if kind=="python":
        match=re.search(r"Ran (\d+) tests? in",output);skip=re.search(r"skipped=(\d+)",output)
        return (max(0,int(match.group(1))-(int(skip.group(1)) if skip else 0)) if match else 0,int(skip.group(1)) if skip else 0)
    if kind=="replay":
        match=re.search(r"Lists: (\d+)/(\d+) matched\.",output)
        return (int(match.group(1)) if match and match.group(1)==match.group(2) else 0,0)
    return (1,0)

def private_log(path,process):
    path.write_text(process.stdout+process.stderr);path.chmod(0o600)

def swift_locations(logs):
    return ["--cache-path",str(logs/"swift-cache"),"--config-path",str(logs/"swift-config"),"--security-path",str(logs/"swift-security")]

def prepare_production(repo,logs,run):
    if not verify_production_locks(repo):return
    for package in production_packages(repo):
        argv=["swift","package","--package-path",str(repo/"apps/apple"/package),*swift_locations(logs),"resolve"]
        try:process=run(argv,cwd=repo)
        except (OSError,subprocess.SubprocessError):raise PackageLockFailure("PRODUCTION_PACKAGE_PREPARATION_FAILED") from None
        private_log(logs/("resolve-"+package+".log"),process)
        if process.returncode:raise PackageLockFailure("PRODUCTION_PACKAGE_PREPARATION_FAILED")
        verify_production_locks(repo)

def retention_helper_required(repo):
    """Trigger a real host build; fixture sources cannot silently lose its gate.

    This conservative declaration scan does not replace Swift's manifest/product
    validation: the mandatory build below is the compiler's actual proof.
    """
    repo=Path(repo)
    manifest=repo/"apps/apple/KoeKit/Package.swift"
    helper=repo/"apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift"
    tests=repo/"apps/apple/KoeKit/Tests/KoeStoreTests/RetentionObservationProcessTests.swift"
    if any(path.is_symlink() for path in (manifest,helper,tests)):
        raise PackageLockFailure("RETENTION_HELPER_SOURCE_UNSAFE")
    try:text=manifest.read_text(encoding="utf-8")
    except (OSError,UnicodeError):raise PackageLockFailure("RETENTION_HELPER_REQUIREMENT_UNAVAILABLE") from None
    declared=bool(re.search(r'\.executableTarget\s*\(\s*name\s*:\s*"RetentionProcessHarness"\s*[,)]',text))
    if not declared and not helper.exists() and not tests.exists():return False
    if not declared:raise PackageLockFailure("RETENTION_HELPER_DECLARATION_MISSING")
    if not helper.is_file():raise PackageLockFailure("RETENTION_HELPER_SOURCE_MISSING")
    return True

def build_native(repo,logs,run):
    project=logs/"project";project.mkdir(exist_ok=True)
    generation=["xcodegen","generate","--spec",str(repo/"apps/apple/project.yml"),"--project",str(project)]
    process=run(generation,cwd=repo);private_log(logs/"app-0.log",process)
    if process.returncode:raise ValueError("native_app_generation_failed")
    koe_app=(repo/"apps/apple/KoeApp").exists()
    for name in ("KoeKit","KoeProbe",*(["KoeApp"] if koe_app else [])):
        target=project/name
        if target.exists() and not target.is_symlink():target.rename(project/(name+"-generated"))
        if not target.exists():target.symlink_to(repo/"apps/apple"/name,target_is_directory=True)
    common=["xcodebuild","-project",str(project/"KoeProbe.xcodeproj"),"-scheme","KoeProbe","-configuration","Debug","-destination","platform=macOS","-derivedDataPath",str(logs/"derived"),"-clonedSourcePackagesDirPath",str(logs/"packages"),"-packageCachePath",str(logs/"package-cache"),"-disablePackageRepositoryCache"]
    verify_production_locks(repo)
    required=native_requires_grdb(repo,project,run,logs,swift_options=swift_locations(logs))
    # Always genuinely resolve the selected local App graph, including an
    # empty external graph. Resolve and strict build share all Xcode locations.
    resolution=run(common+["-resolvePackageDependencies"],cwd=repo)
    private_log(logs/"app-resolve.log",resolution)
    if resolution.returncode:raise PackageLockFailure("NATIVE_PACKAGE_PREPARATION_FAILED")
    verify_native_lock(project/"KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",required)
    verify_production_locks(repo)
    build=common+["-disableAutomaticPackageResolution","-skipPackageUpdates","build","CODE_SIGNING_ALLOWED=NO"]
    process=run(build,cwd=repo);private_log(logs/"app-1.log",process)
    if process.returncode:raise ValueError("native_app_build_failed")
    verify_native_lock(project/"KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",required)
    with (logs/"derived/Build/Products/Debug/KoeProbe.app/Contents/Info.plist").open("rb") as stream:info=plistlib.load(stream)
    value=info.get("NSBluetoothAlwaysUsageDescription")
    if not isinstance(value,str) or not value.strip() or not info.get("CFBundleIdentifier"):raise ValueError("bundle_declaration_missing")
    with (repo/"apps/apple/KoeProbe/Info.plist").open("rb") as stream:expected=plistlib.load(stream)
    if value!=expected.get("NSBluetoothAlwaysUsageDescription"):raise ValueError("bundle_declaration_differs_from_source")
    if koe_app:
        build_koe_app(repo,logs,run,build)
        verify_native_lock(project/"KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",required)
        verify_production_locks(repo)
    return build,logs/"app-1.log"

def build_koe_app(repo,logs,run,probe_build):
    """Release is what users get; KoeAppTests already compile the package for Debug."""
    build=list(probe_build)
    build[build.index("-scheme")+1]="Koe";build[build.index("-configuration")+1]="Release"
    process=run(build,cwd=repo);private_log(logs/"app-koe.log",process)
    if process.returncode:raise ValueError("koe_app_build_failed")
    contents=logs/"derived/Build/Products/Release/koe.app/Contents"
    with (contents/"Info.plist").open("rb") as stream:info=plistlib.load(stream)
    if info.get("CFBundleIdentifier")!="com.anzchy.koe":raise ValueError("koe_app_identity_differs")
    binary=(contents/"MacOS/koe").read_bytes()
    if DEMO_MARKER in binary:raise ValueError("koe_app_contains_demo_content")
    if KEYCHAIN_CHECK_OPTION in binary:raise ValueError("koe_app_contains_keychain_check")

def real_run(plan,*,strict_26=False,run=invoke,log_root=None):
    repo=Path(plan["repo"]);out={k:v for k,v in plan.items() if k!="checks"};out["checks"]=[]
    if plan["status"]!="ready":return out
    logs=Path(log_root) if log_root else repo/".koe-evidence"/"checks"/str(uuid.uuid4())
    if not logs.is_absolute():logs=repo/logs
    if repo.resolve() not in logs.resolve().parents or ".koe-evidence" not in logs.relative_to(repo).parts:
        raise ValueError("evidence_root_outside_private_checkout_area")
    for ancestor in [logs,*logs.parents]:
        if ancestor==repo:break
        if ancestor.is_symlink():raise ValueError("evidence_symlink_not_allowed")
    if logs.exists() and any(logs.iterdir()):raise ValueError("evidence_directory_not_empty")
    logs.mkdir(parents=True,exist_ok=True,mode=0o700);os.chmod(logs,0o700)
    facts={}
    for key,argv in (("head",["git","rev-parse","HEAD"]),("os",["sw_vers","-productVersion"]),("xcode",["xcodebuild","-version"]),("ios_sdk",["xcrun","--sdk","iphonesimulator","--show-sdk-version"])):
        if key=="head" or plan["apple"]=="applicable":
            try:
                p=run(argv,cwd=repo,timeout=30);facts[key]=p.stdout.strip() if not p.returncode else "unavailable"
            except (OSError,subprocess.SubprocessError):facts[key]="unavailable"
    out["environment"]=facts
    if strict_26 and plan["apple"]=="applicable" and (not facts.get("os","").startswith("26.") or not facts.get("ios_sdk","").startswith("26.")):
        out.update(status="blocked",issues=["required_26_environment_unavailable"]);return out
    if plan["apple"]=="applicable":
        try:prepare_production(repo,logs,run)
        except PackageLockFailure as error:
            out.update(status="blocked",issues=[str(error)]);return out
    helper_ready=False
    for item in plan["checks"]:
        name=item["name"];started=time.monotonic();prerequisites=[]
        try:
            argv=item["argv"]
            if name=="koekit-tests" and uses_store(repo) and not helper_ready:
                raise PackageLockFailure("CLI_HELPER_PREBUILD_REQUIRED")
            if name=="koekit-tests" and retention_helper_required(repo):
                build=["swift","build","--package-path","apps/apple/KoeKit","--product","RetentionProcessHarness","--disable-automatic-resolution","-Xswiftc","-strict-concurrency=complete",*swift_locations(logs)]
                before=time.monotonic();process=run(build,cwd=repo)
                evidence=logs/"retention-helper-build.log";private_log(evidence,process)
                prerequisites.append(dict(name="retention-process-helper",kind="build",status="passed" if not process.returncode else "failed",
                    command=build,exit_code=process.returncode,duration=time.monotonic()-before,
                    evidence=str(evidence.relative_to(repo)),sha256=hashlib.sha256(evidence.read_bytes()).hexdigest(),executed=1,test_count=0,skipped=0))
                if process.returncode:raise PackageLockFailure("RETENTION_HELPER_PREBUILD_FAILED")
                verify_production_locks(repo)
            if name=="koekit-tests" and pr46_applicable(repo):
                prerequisite_started=time.monotonic()
                try:
                    host_argv=build_pr46_host(repo,logs,run,swift_locations(logs))
                except (ValueError,OSError,subprocess.SubprocessError):
                    out["checks"].append(dict(name="pr46-host-build",status="blocked",reason="PR46_HOST_PREREQUISITE_FAILED",kind="build",executed=0,test_count=0,skipped=0,exit_code=None,duration=time.monotonic()-prerequisite_started))
                    out["checks"].append(dict(name=name,status="blocked",reason="PR46_HOST_PREREQUISITE_REQUIRED",kind="swift",executed=0,test_count=0,skipped=0,exit_code=None,duration=time.monotonic()-started))
                    continue
                out["checks"].append(dict(name="pr46-host-build",status="passed",kind="build",command=host_argv,executed=1,test_count=0,skipped=0,exit_code=0,duration=time.monotonic()-prerequisite_started,evidence=str((logs/"pr46-host-1.log").relative_to(repo)),sha256=hashlib.sha256((logs/"pr46-host-1.log").read_bytes()).hexdigest()))
            if argv==["INTERNAL_CLI_REPLAY"]:
                build=["swift","build","--package-path","apps/apple/KoeCLI","--product","KoeCLI","--disable-automatic-resolution","-Xswiftc","-strict-concurrency=complete"]
                process=run([*build,*swift_locations(logs)],cwd=repo);private_log(logs/"cli-helper-build.log",process)
                if process.returncode:raise PackageLockFailure("CLI_HELPER_PREBUILD_FAILED")
                verify_production_locks(repo)
                argv=[str(repo/"apps/apple/KoeCLI/.build/debug/KoeCLI"),"contracts/p0/v1/receive.json"]
            if argv==["INTERNAL_IOS_BUILD"]:
                sdk=run(["xcrun","--sdk","iphonesimulator","--show-sdk-path"],cwd=repo,timeout=30)
                if sdk.returncode:raise ValueError("sdk_unavailable")
                if verify_production_locks(repo):
                    preparation=["swift","package","--package-path","apps/apple/KoeKit","--scratch-path",str(logs/"ios"),*swift_locations(logs),"resolve"]
                    prepared=run(preparation,cwd=repo);private_log(logs/"ios-resolve.log",prepared)
                    if prepared.returncode:raise PackageLockFailure("IOS_PACKAGE_PREPARATION_FAILED")
                    verify_production_locks(repo)
                argv=["swift","build","--package-path","apps/apple/KoeKit","--scratch-path",str(logs/"ios"),"--disable-automatic-resolution","--triple","arm64-apple-ios26.0-simulator","--sdk",sdk.stdout.strip(),"-Xswiftc","-strict-concurrency=complete"]
                retention_host=retention_helper_required(repo)
                if uses_store(repo):
                    # The host-evaluated manifest also declares the executable
                    # while cross-compiling. Compile all current shared library
                    # targets through TestSupport and Store, never the host main.
                    shared=argv+(["--target","KoeTestSupport"] if retention_host else [])
                    whole=run([*shared,*swift_locations(logs)],cwd=repo);private_log(logs/"ios-all-shared.log",whole)
                    if whole.returncode:raise ValueError("ios_shared_build_failed")
                    argv.extend(["--target","KoeStore"] if retention_host else ["--product","KoeStore"])
            if argv==["INTERNAL_APP_BUILD"]:
                argv,evidence=build_native(repo,logs,run);row=dict(name=name,status="passed",duration=time.monotonic()-started,exit_code=0,evidence=str(evidence.relative_to(repo)),command=argv,executed=1,test_count=1,skipped=0,kind="build",sha256=hashlib.sha256(evidence.read_bytes()).hexdigest())
            else:
                if argv and argv[0]=="swift":argv=[*argv,*swift_locations(logs)]
                domains=item.get("required_domains")
                # Existing manually supplied C1 plans still receive identity gates.
                if domains is None and name=="koekit-tests" and uses_store(repo):domains=["KoeStoreTests","KoeKitTests"]
                if domains:
                    report_dir=logs/(name+"-xunit");report_dir.mkdir(mode=0o700)
                    xunit=report_dir/"execution.xml"
                    argv=[*argv,"--xunit-output",str(xunit)]
                p=run(argv,cwd=repo);output=p.stdout+p.stderr
                file=logs/(name+".log");file.write_text(output);file.chmod(0o600)
                good=not p.returncode and checked_count(item.get("count"),output,None if domains else item.get("expected_products"))
                domain_receipt=None
                if domains and not p.returncode:
                    domain_receipt=verify_execution(output,xunit,domains)
                    good=good and domain_receipt["passed"]
                if name=="cli-replay":helper_ready=good
                executed,skipped=counts(item.get("count"),output)
                row=dict(name=name,status="passed" if good else "failed",exit_code=p.returncode,duration=time.monotonic()-started,evidence=str(file.relative_to(repo)),command=argv,executed=executed,test_count=executed+skipped,skipped=skipped,kind=item.get("count") or "static",sha256=hashlib.sha256(file.read_bytes()).hexdigest())
                if item.get("count")=="swift":row["products"]=swift_summary(output)["products"]
                if domain_receipt:row["domains"]=domain_receipt["domains"]
        except PackageLockFailure as error:
            row=dict(name=name,status="blocked",reason=str(error),duration=time.monotonic()-started,executed=0,test_count=0,skipped=0,exit_code=None,kind=item.get("count") or "build")
        except (OSError,ValueError,subprocess.SubprocessError):
            row=dict(name=name,status="blocked",reason="check_execution_failed",duration=time.monotonic()-started,executed=0,test_count=0,skipped=0,exit_code=None,kind=item.get("count") or "build")
        if prerequisites:row["prerequisites"]=prerequisites
        out["checks"].append(row)
    out["status"]="passed" if out["checks"] and all(r["status"]=="passed" for r in out["checks"]) else "failed"
    return out

def attach_receipts(result,task_id,attempt):
    head=result.get("environment",{}).get("head","")
    if not task_id or not attempt or not re.fullmatch(r"[0-9a-f]{40}",head):
        raise ValueError("receipt_context_incomplete")
    receipts={}
    for item in result.get("checks",[]):
        if item["status"]!="passed" or item.get("executed",0)<1 or item.get("skipped")!=0:
            continue
        receipts[item["name"]]=dict(task_id=task_id,attempt=attempt,head=head,status="PASS",
            executed=item["executed"],skipped=item["skipped"],kind=item["kind"],
            command=item["command"],exit_code=item["exit_code"],evidence=item["evidence"],sha256=item["sha256"])
        if item.get("prerequisites"):receipts[item["name"]]["prerequisites"]=item["prerequisites"]
    result["trusted_checks"]=receipts
    return result

def output_relative(repo,output):
    repo=Path(repo).resolve();target=Path(output)
    if ".." in target.parts or "\\" in str(target):raise ValueError("unsafe_output")
    relative=target.relative_to(repo) if target.is_absolute() else target
    if len(relative.parts)<2 or relative.parts[0]!=".koe-evidence":
        raise ValueError("output_outside_evidence")
    current=repo
    for part in relative.parts:
        current=current/part
        if current.is_symlink():raise ValueError("output_symlink")
    return relative


def write_output(repo,output,text):
    repo=Path(repo).resolve();relative=output_relative(repo,output)
    flags=os.O_RDONLY|os.O_DIRECTORY|getattr(os,"O_NOFOLLOW",0)
    current=os.open(repo,flags)
    name=None
    try:
        for component in relative.parts[:-1]:
            try:os.mkdir(component,mode=0o700,dir_fd=current)
            except FileExistsError:pass
            next_fd=os.open(component,flags,dir_fd=current)
            os.close(current);current=next_fd
        try:
            existing=os.stat(relative.name,dir_fd=current,follow_symlinks=False)
            if not stat.S_ISREG(existing.st_mode):raise ValueError("output_not_regular")
        except FileNotFoundError:pass
        name=".koe-output-"+uuid.uuid4().hex+".tmp"
        fd=os.open(name,os.O_WRONLY|os.O_CREAT|os.O_EXCL|getattr(os,"O_NOFOLLOW",0),0o600,dir_fd=current)
        with os.fdopen(fd,"w") as stream:
            os.fchmod(stream.fileno(),0o600)
            stream.write(text+"\n");stream.flush();os.fsync(stream.fileno())
        os.replace(name,relative.name,src_dir_fd=current,dst_dir_fd=current)
        name=None
        os.fsync(current)
    finally:
        if name is not None:
            try:os.unlink(name,dir_fd=current)
            except FileNotFoundError:pass
        os.close(current)
    return repo/relative

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--repo",type=Path,default=Path.cwd());p.add_argument("--profile",choices=("skills","apple","auto"),default="auto")
    p.add_argument("--python",default=sys.executable);p.add_argument("--strict-26",action="store_true")
    p.add_argument("--plan-only",action="store_true",help="read-only plan, no builds, logs or writes");p.add_argument("--output",type=Path);p.add_argument("--evidence-root",type=Path);p.add_argument("--task-id");p.add_argument("--attempt")
    p.add_argument("--requires-retention-helper",action="store_true",help="read-only host fixture requirement query; exit 3 when absent")
    a=p.parse_args()
    try:
        repo=a.repo.resolve()
        if a.requires_retention_helper:return 0 if retention_helper_required(repo) else 3
        if a.output and not a.plan_only:output_relative(repo,a.output)
        plan=plan_checks(repo,a.profile,a.python)
        result=plan if a.plan_only else real_run(plan,strict_26=a.strict_26,log_root=a.evidence_root)
        if not a.plan_only and (a.task_id or a.attempt):result=attach_receipts(result,a.task_id,a.attempt)
        text=json.dumps(result,ensure_ascii=False,sort_keys=True,indent=2)
        if a.output and not a.plan_only:write_output(repo,a.output,text)
    except (OSError,ValueError,TypeError,KeyError,subprocess.SubprocessError):
        result=dict(schema=1,status="blocked",issues=["source_plan_or_output_unavailable"])
        text=json.dumps(result,ensure_ascii=False,sort_keys=True,indent=2)
    print(text);return 0 if result["status"] in ("passed","ready") else 1

if __name__=="__main__":raise SystemExit(main())
