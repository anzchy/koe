import json
import sys
from unittest.mock import patch
from pathlib import Path
import subprocess
import tempfile
import unittest
from check import plan_checks,checked_count,real_run,attach_receipts,write_output
from preflight import package_requirements
class Checks(unittest.TestCase):
    @staticmethod
    def supported_xcode_argv(argv):
        if not argv or argv[0]!="xcodebuild":return True
        pairs={"-project","-scheme","-configuration","-destination","-derivedDataPath","-clonedSourcePackagesDirPath","-packageCachePath"}
        switches={"-disablePackageRepositoryCache","-resolvePackageDependencies","-disableAutomaticPackageResolution","-skipPackageUpdates","build","CODE_SIGNING_ALLOWED=NO"}
        index=1
        while index<len(argv):
            value=argv[index]
            if value in pairs:
                if index+1>=len(argv) or not argv[index+1] or argv[index+1].startswith("-"):return False
                index+=2
            elif value in switches:index+=1
            else:return False
        return True

    def strict_native_run(self,repo,logs,calls):
        import plistlib
        def run(argv,**kwargs):
            calls.append(list(argv))
            if argv[:3]==["git","rev-parse","HEAD"]:return subprocess.CompletedProcess(argv,0,"f"*40,"")
            if argv[:2]==["sw_vers","-productVersion"]:return subprocess.CompletedProcess(argv,0,"26.2","")
            if argv[:2]==["xcodebuild","-version"]:return subprocess.CompletedProcess(argv,0,"Xcode 26.2","")
            if "--show-sdk-version" in argv:return subprocess.CompletedProcess(argv,0,"26.2","")
            if "--show-sdk-path" in argv:return subprocess.CompletedProcess(argv,0,str(repo/"Synthetic.sdk"),"")
            if argv[0]=="xcodebuild" and not self.supported_xcode_argv(argv):
                return subprocess.CompletedProcess(argv,64,"","synthetic unsupported tool argument")
            if "-resolvePackageDependencies" in argv:
                lock=logs/"project/KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved";lock.parent.mkdir(parents=True,exist_ok=True)
                lock.write_text(json.dumps(dict(version=3,originHash="b"*64,pins=[dict(identity="grdb.swift",kind="remoteSourceControl",location="https://github.com/groue/GRDB.swift.git",state=dict(version="7.12.1",revision="ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d"))])))
            if argv[0]=="xcodebuild" and "build" in argv:
                info=logs/"derived/Build/Products/Debug/KoeProbe.app/Contents/Info.plist";info.parent.mkdir(parents=True,exist_ok=True)
                info.write_bytes(plistlib.dumps(dict(NSBluetoothAlwaysUsageDescription="synthetic use",CFBundleIdentifier="synthetic.bundle")))
            if argv and argv[0].endswith("KoeCLI"):return subprocess.CompletedProcess(argv,0,"Lists: 9/9 matched.","")
            if argv[:2]==["swift","test"]:
                return subprocess.CompletedProcess(argv,0,"◇ Test run started.\n✔ Test run with 18 tests in 2 suites passed\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed","")
            return subprocess.CompletedProcess(argv,0,"","")
        return run

    def test_native_argv_rejects_swiftpm_flags_and_returns_exact_executed_command(self):
        from check import build_native
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True);calls=[]
            run=self.strict_native_run(repo,logs,calls)
            try:recorded,evidence=build_native(repo,logs,run)
            except ValueError:self.fail("native build received unsupported tool arguments")
            native=[a for a in calls if a[0]=="xcodebuild"]
            executed=next(a for a in native if "build" in a)
            self.assertEqual(recorded,executed)
            self.assertEqual(evidence,logs/"app-1.log")
            resolve=next(a for a in native if "-resolvePackageDependencies" in a)
            for flag in ("-project","-derivedDataPath","-clonedSourcePackagesDirPath","-packageCachePath"):
                self.assertEqual(resolve[resolve.index(flag)+1],executed[executed.index(flag)+1])
            self.assertIn("-disableAutomaticPackageResolution",executed);self.assertIn("-skipPackageUpdates",executed)
            for bad in ("--cache-path","--config-path","--security-path","--synthetic-unknown"):
                self.assertEqual(run([*executed,bad,"synthetic"],cwd=repo).returncode,64)

    def test_native_receipt_command_is_identical_to_strict_adapter_execution(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo);logs=repo/".koe-evidence/native";calls=[]
            plan=dict(schema=1,profile="apple",repo=str(repo),status="ready",issues=[],apple="applicable",checks=[dict(name="native-app-build",argv=["INTERNAL_APP_BUILD"],count=None)])
            out=real_run(plan,run=self.strict_native_run(repo,logs,calls),log_root=logs)
            self.assertEqual(out["checks"][0]["status"],"passed")
            executed=next(a for a in calls if a[0]=="xcodebuild" and "build" in a)
            self.assertEqual(out["checks"][0]["command"],executed)

    def test_swiftpm_operations_retain_their_own_cache_config_security_flags(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo);logs=repo/".koe-evidence/swift";calls=[]
            plan=dict(schema=1,profile="apple",repo=str(repo),status="ready",issues=[],apple="applicable",checks=[
                dict(name="cli-replay",argv=["INTERNAL_CLI_REPLAY"],count="replay"),
                dict(name="koekit-tests",argv=["swift","test","--package-path","apps/apple/KoeKit","--disable-automatic-resolution"],count="swift",expected_products=2),
                dict(name="ios-shared-build",argv=["INTERNAL_IOS_BUILD"],count=None)])
            out=real_run(plan,run=self.strict_native_run(repo,logs,calls),log_root=logs)
            self.assertEqual(out["status"],"passed")
            swift=[a for a in calls if a[0]=="swift"]
            self.assertTrue(any(a[1]=="package" for a in swift));self.assertTrue(any(a[1]=="build" for a in swift));self.assertTrue(any(a[1]=="test" for a in swift))
            for argv in swift:
                for flag,suffix in (("--cache-path","swift-cache"),("--config-path","swift-config"),("--security-path","swift-security")):
                    self.assertEqual(argv[argv.index(flag)+1],str(logs/suffix))

    def test_all_swift_products_count_and_any_zero_or_failure_rejects(self):
        from check import counts
        report="◇ Test run started.\n✔ Test run with 18 tests in 2 suites passed after 0.1 seconds.\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed after 0.2 seconds."
        self.assertEqual(counts("swift",report),(233,0))
        self.assertTrue(checked_count("swift",report))
        self.assertFalse(checked_count("swift",report.replace("18 tests","0 tests")))
        self.assertFalse(checked_count("swift",report.replace("18 tests in 2 suites passed","18 tests in 2 suites failed")))

    def production_fixture(self,repo):
        import plistlib
        for name in ("KoeKit","KoeCLI","KoeProbe"):
            path=repo/"apps/apple"/name;path.mkdir(parents=True)
            (path/"Package.swift").write_text('let x = "KoeStore GRDB"')
            (path/"Package.resolved").write_text(json.dumps(dict(version=3,originHash="a"*64,pins=[dict(identity="grdb.swift",kind="remoteSourceControl",location="https://github.com/groue/GRDB.swift.git",state=dict(version="7.12.1",revision="ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d"))])))
        (repo/"contracts/p0/v1").mkdir(parents=True);(repo/"contracts/p0/v1/receive.json").write_text("{}")
        (repo/"apps/apple/project.yml").write_text("synthetic")
        (repo/"apps/apple/KoeProbe/Info.plist").write_bytes(plistlib.dumps(dict(NSBluetoothAlwaysUsageDescription="synthetic use")))

    def test_cli_helper_is_genuinely_built_before_store_product_tests(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo)
            plan=plan_checks(repo,"apple",tools={n:n for n in ("swift","xcrun","xcodegen","xcodebuild")})
            self.assertEqual(plan["status"],"ready")
            names=[x["name"] for x in plan["checks"]]
            self.assertLess(names.index("cli-replay"),names.index("koekit-tests"))

    def test_native_project_resolves_then_verifies_actual_pin_in_same_locations(self):
        import plistlib
        from check import build_native
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True)
            calls=[]
            def run(argv,**kw):
                calls.append(argv)
                if argv[0]=="xcodebuild" and not self.supported_xcode_argv(argv):return subprocess.CompletedProcess(argv,64,"","synthetic unsupported tool argument")
                project=logs/"project/KoeProbe.xcodeproj"
                if "-resolvePackageDependencies" in argv:
                    lock=project/"project.xcworkspace/xcshareddata/swiftpm/Package.resolved";lock.parent.mkdir(parents=True,exist_ok=True)
                    lock.write_text(json.dumps(dict(version=3,originHash="b"*64,pins=[dict(identity="grdb.swift",kind="remoteSourceControl",location="https://github.com/groue/GRDB.swift.git",state=dict(version="7.12.1",revision="ba709ef3c4976c5bde0eea7e997d6a7e31ac1c8d"))])))
                if "build" in argv:
                    info=logs/"derived/Build/Products/Debug/KoeProbe.app/Contents/Info.plist";info.parent.mkdir(parents=True)
                    info.write_bytes(plistlib.dumps(dict(NSBluetoothAlwaysUsageDescription="synthetic use",CFBundleIdentifier="synthetic.bundle")))
                return subprocess.CompletedProcess(argv,0,"synthetic","synthetic-private-marker")
            build_native(repo,logs,run)
            resolves=[a for a in calls if "-resolvePackageDependencies" in a];builds=[a for a in calls if "build" in a]
            self.assertEqual(len(resolves),1)
            for flag in ("-project","-derivedDataPath","-clonedSourcePackagesDirPath","-packageCachePath"):
                self.assertEqual(resolves[0][resolves[0].index(flag)+1],builds[0][builds[0].index(flag)+1])
            self.assertIn("-disableAutomaticPackageResolution",builds[0]);self.assertIn("-skipPackageUpdates",builds[0])

    def test_missing_or_drifted_project_pin_never_reaches_native_build(self):
        from check import build_native
        for drift in (None,"7.12.2"):
            with self.subTest(drift=drift),tempfile.TemporaryDirectory() as temp:
                repo=Path(temp);self.production_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True);built=[]
                def run(argv,**kw):
                    if argv[0]=="xcodebuild" and not self.supported_xcode_argv(argv):return subprocess.CompletedProcess(argv,64,"","synthetic unsupported tool argument")
                    if "-resolvePackageDependencies" in argv and drift:
                        lock=logs/"project/KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved";lock.parent.mkdir(parents=True)
                        lock.write_text(json.dumps(dict(version=3,originHash="b"*64,pins=[dict(identity="grdb.swift",kind="remoteSourceControl",location="https://github.com/groue/GRDB.swift.git",state=dict(version=drift,revision="f"*40))])))
                    if "build" in argv:
                        import plistlib
                        built.append(argv)
                        info=logs/"derived/Build/Products/Debug/KoeProbe.app/Contents/Info.plist";info.parent.mkdir(parents=True)
                        info.write_bytes(plistlib.dumps(dict(NSBluetoothAlwaysUsageDescription="synthetic use",CFBundleIdentifier="synthetic.bundle")))
                    return subprocess.CompletedProcess(argv,0,"","")
                with self.assertRaises(ValueError):build_native(repo,logs,run)
                self.assertEqual(built,[])

    def test_real_run_prepares_and_prebuilds_before_recording_both_test_products(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo);calls=[]
            plan=dict(schema=1,profile="apple",repo=str(repo),status="ready",issues=[],apple="applicable",checks=[
                dict(name="cli-replay",argv=["INTERNAL_CLI_REPLAY"],count="replay"),
                dict(name="koekit-tests",argv=["swift","test","--package-path","apps/apple/KoeKit","--disable-automatic-resolution"],count="swift",expected_products=2)])
            def run(argv,**kw):
                calls.append(argv)
                text=""
                if argv[:3]==["git","rev-parse","HEAD"]:text="f"*40
                elif argv[:2]==["sw_vers","-productVersion"]:text="26.2"
                elif "--show-sdk-version" in argv:text="26.2"
                elif argv[0].endswith("KoeCLI"):text="Lists: 9/9 matched."
                elif argv[:2]==["swift","test"]:text="◇ Test run started.\n✔ Test run with 18 tests in 2 suites passed\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed"
                return subprocess.CompletedProcess(argv,0,text,"")
            out=real_run(plan,run=run,log_root=repo/".koe-evidence/check")
            self.assertEqual(out["status"],"passed")
            self.assertEqual(out["checks"][1]["executed"],233)
            self.assertEqual(len(out["checks"][1]["products"]),2)
            packages=[i for i,a in enumerate(calls) if a[:2]==["swift","package"]]
            build=next(i for i,a in enumerate(calls) if a[:2]==["swift","build"])
            test=next(i for i,a in enumerate(calls) if a[:2]==["swift","test"])
            self.assertEqual(len(packages),3);self.assertLess(max(packages),build);self.assertLess(build,test)

    def test_cli_failure_blocks_store_tests_instead_of_using_a_stale_helper(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo);calls=[]
            plan=dict(schema=1,profile="apple",repo=str(repo),status="ready",issues=[],apple="applicable",checks=[
                dict(name="cli-replay",argv=["INTERNAL_CLI_REPLAY"],count="replay"),
                dict(name="koekit-tests",argv=["swift","test"],count="swift",expected_products=2)])
            def run(argv,**kw):
                calls.append(argv)
                text=""
                if argv[:3]==["git","rev-parse","HEAD"]:text="f"*40
                elif argv[:2]==["sw_vers","-productVersion"]:text="26.2"
                elif "--show-sdk-version" in argv:text="26.2"
                elif argv[:2]==["xcodebuild","-version"]:text="Xcode 26.2"
                elif argv[:2]==["swift","build"]:text="synthetic-private-marker"
                return subprocess.CompletedProcess(argv,1 if argv[:2]==["swift","build"] else 0,text,"")
            out=real_run(plan,run=run,log_root=repo/".koe-evidence/check")
            self.assertEqual(out["checks"][1]["reason"],"CLI_HELPER_PREBUILD_REQUIRED")
            self.assertFalse(any(a[:2]==["swift","test"] for a in calls))
            self.assertNotIn("synthetic-private-marker",json.dumps(out))

    def test_ci_routes_real_apple_sources_to_probe_and_app_checks(self):
        workflow=Path(__file__).resolve().parents[4]/".github/workflows/koe-delegator.yml"
        jobs=json.loads(workflow.read_text())["jobs"]
        self.assertIn("needs.inspect.outputs.apple",jobs["apple-probe"]["if"])
        runs=[step.get("run","") for step in jobs["apple-probe"]["steps"]]
        self.assertTrue(any("--profile apple --strict-26" in line for line in runs))
        self.assertTrue(any("--profile skills" in step.get("run","") for step in jobs["inspect"]["steps"]))

    def fixture_skill(self,repo):
        scripts=repo/".agents/skills/koe-delegator/scripts"
        scripts.mkdir(parents=True)
        (scripts/"test_listener.py").write_text("import unittest\nclass Probe(unittest.TestCase):\n def test_ok(self): self.assertTrue(True)\n")

    def run_cli(self,repo,cwd,output):
        script=Path(__file__).with_name("check.py").resolve()
        return subprocess.run([sys.executable,"-B",str(script),"--repo",str(repo),
            "--profile","skills","--output",str(output)],cwd=cwd,capture_output=True,text=True)

    def test_cli_output_is_relative_to_selected_repo(self):
        with tempfile.TemporaryDirectory() as selected,tempfile.TemporaryDirectory() as caller:
            repo=Path(selected).resolve();self.fixture_skill(repo)
            proc=self.run_cli(repo,caller,".koe-evidence/nested/result.json")
            self.assertEqual(proc.returncode,0,proc.stdout+proc.stderr)
            result=json.loads((repo/".koe-evidence/nested/result.json").read_text())
            self.assertEqual(result["status"],"passed")
            self.assertFalse((Path(caller)/".koe-evidence").exists())

    def test_cli_output_rejects_escape_and_reports_fixed_error(self):
        with tempfile.TemporaryDirectory() as selected,tempfile.TemporaryDirectory() as caller:
            repo=Path(selected).resolve();self.fixture_skill(repo)
            for output in (".koe-evidence/../escape.json",str(Path(caller)/"outside.json"),"ordinary.json"):
                proc=self.run_cli(repo,caller,output)
                self.assertEqual(proc.returncode,1)
                self.assertEqual(json.loads(proc.stdout)["status"],"blocked")
                self.assertNotIn("Traceback",proc.stderr+proc.stdout)
                self.assertNotIn(caller,proc.stderr+proc.stdout)
            self.assertFalse((Path(caller)/"outside.json").exists())

    def test_cli_output_rejects_symlink_parent_and_file(self):
        with tempfile.TemporaryDirectory() as selected,tempfile.TemporaryDirectory() as caller:
            repo=Path(selected).resolve();self.fixture_skill(repo)
            outside=Path(caller)/"private-value";outside.write_text("do-not-touch")
            (repo/".koe-evidence").symlink_to(caller,target_is_directory=True)
            proc=self.run_cli(repo,caller,".koe-evidence/result.json")
            self.assertEqual(proc.returncode,1)
            (repo/".koe-evidence").unlink();(repo/".koe-evidence").mkdir()
            (repo/".koe-evidence/result.json").symlink_to(outside)
            proc=self.run_cli(repo,caller,".koe-evidence/result.json")
            self.assertEqual(proc.returncode,1)
            self.assertEqual(outside.read_text(),"do-not-touch")
            self.assertNotIn("Traceback",proc.stderr+proc.stdout)

    def test_output_replacement_is_atomic_private_and_preserves_on_failure(self):
        with tempfile.TemporaryDirectory() as selected:
            repo=Path(selected).resolve()
            target=write_output(repo,Path(".koe-evidence/result.json"),"old")
            before=target.stat().st_ino
            write_output(repo,target,"new")
            self.assertEqual(target.read_text(),"new\n")
            self.assertNotEqual(target.stat().st_ino,before)
            self.assertEqual(target.stat().st_mode & 0o777,0o600)
            with patch("check.os.replace",side_effect=OSError("private detail")),self.assertRaises(OSError):
                write_output(repo,target,"partial")
            self.assertEqual(target.read_text(),"new\n")
            self.assertEqual(list(target.parent.glob(".koe-output-*.tmp")),[])

    def test_plan_only_output_does_not_write(self):
        with tempfile.TemporaryDirectory() as selected,tempfile.TemporaryDirectory() as caller:
            repo=Path(selected).resolve();self.fixture_skill(repo)
            script=Path(__file__).with_name("check.py").resolve()
            proc=subprocess.run([sys.executable,"-B",str(script),"--repo",str(repo),
                "--profile","skills","--plan-only","--output",".koe-evidence/result.json"],
                cwd=caller,capture_output=True,text=True)
            self.assertEqual(proc.returncode,0,proc.stdout+proc.stderr)
            self.assertFalse((repo/".koe-evidence").exists())
            self.assertFalse((Path(caller)/".koe-evidence").exists())

    def test_apple_required_sources_absent_blocks(self):
        with tempfile.TemporaryDirectory() as t:self.assertEqual(plan_checks(t,"apple",tools={})["status"],"blocked")
    def test_auto_without_apple_explicitly_not_applicable(self):
        with tempfile.TemporaryDirectory() as t:
            p=Path(t)/".agents/skills/koe-delegator/scripts";p.mkdir(parents=True);(p/"test_listener.py").write_text("")
            plan=plan_checks(t,"auto",tools={})
            self.assertEqual((plan["status"],plan["apple"],len(plan["checks"])),("ready","not_applicable",1))
    def test_missing_koedownload_manifest_dependency(self):
        with tempfile.TemporaryDirectory() as t:
            p=Path(t)/"apps/apple/KoeProbe";(p/"Core").mkdir(parents=True)
            (p/"Package.swift").write_text('let x = .product(name: "KoeSession", package: "KoeKit")')
            (p/"Core/Foo.swift").write_text("import KoeDownload\n")
            self.assertEqual(package_requirements(Path(t))[0]["missing"],["KoeDownload"])
    def test_swift_mixed_passed_and_skipped_fails_required(self):
        output="↷ Test disabledExample() skipped: fixture disabled\n✔ Test run with 2 tests in 1 suite passed after 0.1 seconds."
        self.assertFalse(checked_count("swift",output))
        from check import counts
        self.assertEqual(counts("swift",output),(1,1))
        self.assertFalse(checked_count("swift","✔ Test run with 2 tests in 1 suite passed\n1 test disabled"))

    def test_actual_swift_testing_disabled_output_is_blocked(self):
        from check import counts
        output='➜ Test skipped() skipped: "synthetic fixture"\n◇ Test good() started.\n✔ Test good() passed after 0.001 seconds.\n✔ Test run with 2 tests in 0 suites passed after 0.001 seconds.'
        self.assertEqual(counts("swift",output),(1,1))
        self.assertFalse(checked_count("swift",output))
        self.assertEqual(counts("python","Ran 2 tests in 0.1s\nOK (skipped=1)"),(1,1))

    def test_zero_filtered_tests_and_skips_fail(self):
        self.assertFalse(checked_count("swift","Test run with 0 tests in 1 suite passed"))
        self.assertFalse(checked_count("python","Ran 2 tests in 1s\nOK (skipped=1)"))
        self.assertTrue(checked_count("swift","Test run with 50 tests in 18 suites passed"))
        self.assertFalse(checked_count("replay","Lists: 8/9 matched."))
    def test_receipts_include_context_count_and_hash(self):
        with tempfile.TemporaryDirectory() as t:
            plan=dict(schema=1,profile="skills",repo=t,status="ready",issues=[],apple="not_applicable",checks=[dict(name="tests",argv=["fake"],count="python")])
            def run(argv,**kw):
                return subprocess.CompletedProcess(argv,0,"a"*40 if argv[0]=="git" else "Ran 6 tests in 0.1s\nOK","")
            out=attach_receipts(real_run(plan,run=run),"T1","R1")
            receipt=out["trusted_checks"]["tests"]
            self.assertEqual((receipt["status"],receipt["executed"],receipt["skipped"]),("PASS",6,0))
            self.assertEqual(receipt["head"],"a"*40)
            self.assertTrue(receipt["evidence"].startswith(".koe-evidence/"))
            self.assertEqual(len(receipt["sha256"]),64)

    def test_evidence_symlink_rejected(self):
        with tempfile.TemporaryDirectory() as t, tempfile.TemporaryDirectory() as outside:
            root=Path(t);(root/".koe-evidence").symlink_to(outside,target_is_directory=True)
            plan=dict(schema=1,profile="skills",repo=t,status="ready",issues=[],apple="not_applicable",checks=[])
            with self.assertRaises(ValueError):real_run(plan)

    def test_half_present_apple_tree_is_blocked(self):
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);(root/"apps/apple/KoeProbe").mkdir(parents=True)
            (root/"apps/apple/KoeProbe/Package.swift").write_text("placeholder")
            out=plan_checks(root,"auto",tools={})
            self.assertEqual(out["apple"],"applicable");self.assertEqual(out["status"],"blocked")

    def test_return_zero_without_test_receipt_is_not_pass(self):
        with tempfile.TemporaryDirectory() as t:
            plan=dict(schema=1,profile="skills",repo=t,status="ready",issues=[],apple="not_applicable",checks=[dict(name="tests",argv=["fake"],count="python")])
            def run(argv,**kw):return subprocess.CompletedProcess(argv,0,"","")
            self.assertEqual(real_run(plan,run=run,log_root=Path(t)/".koe-evidence/logs")["status"],"failed")
    def test_failure_does_not_leak_raw_output(self):
        with tempfile.TemporaryDirectory() as t:
            plan=dict(schema=1,profile="skills",repo=t,status="ready",issues=[],apple="not_applicable",checks=[dict(name="tests",argv=["fake"],count=None)])
            def run(argv,**kw):return subprocess.CompletedProcess(argv,1,"planted-private-value","")
            out=real_run(plan,run=run,log_root=Path(t)/".koe-evidence/logs")
            self.assertNotIn("planted-private-value",json.dumps(out));self.assertEqual(out["status"],"failed")
if __name__=="__main__":unittest.main()
