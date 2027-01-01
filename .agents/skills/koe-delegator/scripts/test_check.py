import json
import sys
from unittest.mock import patch
from pathlib import Path
import subprocess
import tempfile
import unittest
from check import plan_checks,checked_count,real_run,attach_receipts,write_output
from preflight import package_requirements

# Discover starts in scripts; shared repository fixtures live outside that path.
sys.path.insert(0, str(Path(__file__).resolve().parents[4] / "tests"))
class Checks(unittest.TestCase):
    def retention_gate_run(self,repo,*,declared=True,marker=True,fail_build=False):
        from test_ci_environment import synthetic_domain_report
        repo=repo.resolve()
        self.production_fixture(repo)
        manifest=repo/"apps/apple/KoeKit/Package.swift"
        if declared:
            with manifest.open("a") as stream:stream.write('\npackage.targets.append(.executableTarget(name: "RetentionProcessHarness", dependencies: ["KoeStore"], path: "Tests/RetentionProcessHarness"))\n')
        if marker:
            source=repo/"apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift";source.parent.mkdir(parents=True);source.write_text("// synthetic fixture, never compiled")
            tests=repo/"apps/apple/KoeKit/Tests/KoeStoreTests/RetentionObservationProcessTests.swift";tests.parent.mkdir(parents=True);tests.write_text("// synthetic test marker")
        plan=plan_checks(repo,"apple",tools={n:n for n in ("swift","xcrun","xcodegen","xcodebuild")})
        plan["checks"]=[i for i in plan["checks"] if i["name"] in ("cli-replay","koekit-tests")]
        # A stale executable must not bypass a failed fresh compiler build.
        stale=repo/"apps/apple/KoeKit/.build/debug/RetentionProcessHarness";stale.parent.mkdir(parents=True);stale.write_text("synthetic old binary")
        calls=[]
        def run(argv,**kw):
            calls.append(argv)
            text="";code=0
            if argv[:3]==["git","rev-parse","HEAD"]:text="f"*40
            elif argv[:2]==["sw_vers","-productVersion"]:text="26.7.3"
            elif "--show-sdk-version" in argv:text="26.5"
            elif argv[:2]==["xcodebuild","-version"]:text="Xcode 26.6"
            elif argv[0].endswith("KoeCLI"):text="Lists: 9/9 matched."
            elif argv[:2]==["swift","build"] and "RetentionProcessHarness" in argv:
                code=65 if fail_build else 0;text="synthetic-private-build-detail"
            elif argv[:2]==["swift","test"]:text=synthetic_domain_report(argv)
            return subprocess.CompletedProcess(argv,code,text,"")
        return real_run(plan,run=run,log_root=repo/".koe-evidence/retention-gate"),calls

    def test_retention_helper_is_freshly_built_before_full_tests_with_build_receipt(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);out,calls=self.retention_gate_run(repo)
            self.assertEqual(out["status"],"passed")
            host=next(i for i,a in enumerate(calls) if a[:2]==["swift","build"] and "RetentionProcessHarness" in a)
            test=next(i for i,a in enumerate(calls) if a[:2]==["swift","test"])
            self.assertLess(host,test)
            self.assertEqual(calls[host][calls[host].index("--package-path")+1],"apps/apple/KoeKit")
            self.assertIn("--disable-automatic-resolution",calls[host]);self.assertIn("-strict-concurrency=complete",calls[host])
            for flag in ("--cache-path","--config-path","--security-path"):
                self.assertEqual(calls[host][calls[host].index(flag)+1],calls[test][calls[test].index(flag)+1])
            row=next(r for r in out["checks"] if r["name"]=="koekit-tests")
            self.assertEqual(row["executed"],233) # build did not inflate test count
            prerequisite=row["prerequisites"][0]
            self.assertEqual((prerequisite["kind"],prerequisite["status"],prerequisite["exit_code"],prerequisite["test_count"]),("build","passed",0,0))
            self.assertEqual(prerequisite["command"],calls[host])
            self.assertEqual(len(prerequisite["sha256"]),64)
            receipt=attach_receipts(out,"C5","R6")["trusted_checks"]["koekit-tests"]
            self.assertEqual(receipt["prerequisites"],[prerequisite])

    def test_failed_retention_build_blocks_tests_even_with_stale_executable(self):
        with tempfile.TemporaryDirectory() as temp:
            out,calls=self.retention_gate_run(Path(temp),fail_build=True)
            self.assertNotEqual(out["status"],"passed")
            row=next(r for r in out["checks"] if r["name"]=="koekit-tests")
            self.assertEqual(row["reason"],"RETENTION_HELPER_PREBUILD_FAILED")
            self.assertEqual(row["prerequisites"][0]["exit_code"],65)
            self.assertFalse(any(a[:2]==["swift","test"] for a in calls))
            self.assertNotIn("synthetic-private-build-detail",json.dumps(out))
            self.assertNotIn("koekit-tests",attach_receipts(out,"C5","R6")["trusted_checks"])

    def test_legacy_package_without_retention_target_or_sources_keeps_existing_tests(self):
        with tempfile.TemporaryDirectory() as temp:
            out,calls=self.retention_gate_run(Path(temp),declared=False,marker=False)
            self.assertEqual(out["status"],"passed")
            self.assertFalse(any("RetentionProcessHarness" in a for a in calls))
            self.assertTrue(any(a[:2]==["swift","test"] for a in calls))

    def test_retention_source_without_declaration_cannot_silently_skip_prerequisite(self):
        with tempfile.TemporaryDirectory() as temp:
            out,calls=self.retention_gate_run(Path(temp),declared=False)
            row=next(r for r in out["checks"] if r["name"]=="koekit-tests")
            self.assertEqual(row["reason"],"RETENTION_HELPER_DECLARATION_MISSING")
            self.assertFalse(any(a[:2]==["swift","test"] for a in calls))

    def test_retention_requirement_rejects_symlinked_source_without_exposing_path(self):
        from check import retention_helper_required
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo)
            source=repo/"apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift";source.parent.mkdir(parents=True)
            target=repo/"synthetic-private-source";target.write_text("private-marker");source.symlink_to(target)
            with self.assertRaisesRegex(ValueError,"^RETENTION_HELPER_SOURCE_UNSAFE$"):retention_helper_required(repo)

    def test_read_only_retention_requirement_query_returns_required_or_legacy_absent(self):
        from check import main
        for declared,code in ((True,0),(False,3)):
            with self.subTest(declared=declared),tempfile.TemporaryDirectory() as temp:
                repo=Path(temp);self.production_fixture(repo)
                if declared:
                    manifest=repo/"apps/apple/KoeKit/Package.swift"
                    with manifest.open("a") as stream:stream.write('\nlet fixture = .executableTarget(name: "RetentionProcessHarness", dependencies: [])\n')
                    source=repo/"apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift";source.parent.mkdir(parents=True);source.write_text("// synthetic")
                with patch("sys.argv",["check.py","--repo",str(repo),"--requires-retention-helper"]),patch("check.plan_checks") as plan,patch("check.real_run") as run:
                    self.assertEqual(main(),code)
                    plan.assert_not_called();run.assert_not_called()
                self.assertFalse((repo/".koe-evidence").exists())

    def test_ios_with_declared_host_fixture_builds_shared_targets_without_host_main(self):
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo)
            manifest=repo/"apps/apple/KoeKit/Package.swift"
            with manifest.open("a") as stream:stream.write('\nlet fixture = .executableTarget(name: "RetentionProcessHarness", dependencies: ["KoeStore"])\n')
            source=repo/"apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift";source.parent.mkdir(parents=True);source.write_text("// synthetic fixture")
            logs=repo/".koe-evidence/retention-ios";calls=[]
            plan=dict(schema=1,profile="apple",repo=str(repo),status="ready",issues=[],apple="applicable",checks=[dict(name="ios-shared-build",argv=["INTERNAL_IOS_BUILD"],count=None)])
            out=real_run(plan,run=self.strict_native_run(repo,logs,calls),log_root=logs)
            self.assertEqual(out["status"],"passed")
            builds=[a for a in calls if a[:2]==["swift","build"]]
            self.assertEqual([a[a.index("--target")+1] for a in builds],["KoeTestSupport","KoeStore"])
            self.assertTrue(all("arm64-apple-ios26.0-simulator" in a for a in builds))
            self.assertFalse(any("RetentionProcessHarness" in a or a[:2]==["swift","test"] for a in calls))

    def domain_gate_run(self,root,layout="combined",domains=("KoeStoreTests","KoeKitTests"),disposition="passed",unselected_zero=False):
        from test_ci_environment import synthetic_domain_report
        root=root.resolve()
        self.production_fixture(root)
        plan=plan_checks(root,"apple",tools={n:n for n in ("swift","xcrun","xcodegen","xcodebuild")})
        # Keep actual planned full/domain/CLI test gates; omit unrelated App/iOS
        # builds in this mock so the test specifically detects domain proof.
        plan["checks"]=[i for i in plan["checks"] if i["name"] in ("cli-replay","koekit-tests","cli-tests")]
        calls=[]
        def run(argv,**kw):
            calls.append(argv)
            text=""
            if argv[:3]==["git","rev-parse","HEAD"]:text="f"*40
            elif argv[:2]==["sw_vers","-productVersion"]:text="26.7.3"
            elif "--show-sdk-version" in argv:text="26.5"
            elif argv[:2]==["xcodebuild","-version"]:text="Xcode 26.6"
            elif argv[0].endswith("KoeCLI"):text="Lists: 9/9 matched."
            elif argv[:2]==["swift","test"]:text=synthetic_domain_report(argv,layout=layout,domains=domains,disposition=disposition,unselected_zero=unselected_zero)
            return subprocess.CompletedProcess(argv,0,text,"")
        out=real_run(plan,run=run,log_root=root/".koe-evidence/domain")
        return out,calls

    def test_required_domains_accept_both_actual_combined_and_split_summary_formats(self):
        for layout in ("combined","split"):
            with self.subTest(layout=layout),tempfile.TemporaryDirectory() as temp:
                out,calls=self.domain_gate_run(Path(temp),layout)
                self.assertEqual(out["status"],"passed")
                full=[a for a in calls if a[:2]==["swift","test"] and a[a.index("--package-path")+1].endswith("KoeKit")]
                self.assertTrue(full,"full package execution absent")
                self.assertTrue(all("--filter" not in a and "--xunit-output" in a for a in full),"structured full-domain proof absent")
                row=next(r for r in out["checks"] if r["name"]=="koekit-tests")
                self.assertEqual(row["domains"],{"KoeStoreTests":18,"KoeKitTests":215})

    def test_aggregate_pass_without_required_store_or_kit_domain_is_rejected(self):
        for domain in (("KoeKitTests",),("KoeStoreTests",)):
            with self.subTest(domain=domain),tempfile.TemporaryDirectory() as temp:
                out,_=self.domain_gate_run(Path(temp),"split",domains=domain)
                self.assertNotEqual(out["status"],"passed")

    def test_selected_domain_handles_unselected_zero_but_rejects_missing_failed_disabled_unfinished(self):
        with self.subTest(mode="valid selected with unselected zero"),tempfile.TemporaryDirectory() as temp:
            out,_=self.domain_gate_run(Path(temp),unselected_zero=True)
            self.assertEqual(out["status"],"passed")
        for disposition in ("failed","disabled","unfinished"):
            with self.subTest(disposition=disposition),tempfile.TemporaryDirectory() as temp:
                out,_=self.domain_gate_run(Path(temp),"split",disposition=disposition)
                self.assertNotEqual(out["status"],"passed")

    def test_standard_checker_runs_actual_cli_test_domain_not_only_build_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            out,calls=self.domain_gate_run(Path(temp),"split")
            self.assertEqual(out["status"],"passed")
            self.assertTrue(any(a[:2]==["swift","test"] and "--package-path" in a and a[a.index("--package-path")+1].endswith("KoeCLI") for a in calls),"CLI test domain never executed")


    def native_consumption_fixture(self,repo,consumes_store):
        self.production_fixture(repo)
        kit=repo/"apps/apple/KoeKit/Package.swift"
        kit.write_text('let package = Package(name:"KoeKit", products:[.library(name:"KoeDownload",targets:["KoeDownload"]),.library(name:"KoeStore",targets:["KoeStore"])], dependencies:[.package(url:"https://github.com/groue/GRDB.swift.git",exact:"7.12.1")], targets:[.target(name:"KoeDownload"),.target(name:"KoeStore",dependencies:["KoeDownload",.product(name:"GRDB",package:"GRDB.swift")])])')
        dependencies=['KoeDownload']+(['KoeStore'] if consumes_store else [])
        probe=repo/"apps/apple/KoeProbe/Package.swift"
        refs=','.join('.product(name:"'+name+'",package:"KoeKit")' for name in dependencies)
        probe.write_text('let package=Package(name:"KoeProbe",products:[.library(name:"KoeProbeCore",targets:["KoeProbeCore"])],dependencies:[.package(path:"../KoeKit")],targets:[.target(name:"KoeProbeCore",dependencies:['+refs+'])])')
        (repo/"apps/apple/project.yml").write_text('name: KoeProbe\npackages:\n  KoeProbe:\n    path: KoeProbe\ntargets:\n  KoeProbe:\n    dependencies:\n      - package: KoeProbe\n        product: KoeProbeCore\n')
        return self.native_metadata(repo,consumes_store)

    @staticmethod
    def native_metadata(repo,consumes_store=True):
        return {
            'KoeProbe':dict(name='KoeProbe',dependencies=[{'fileSystem':[dict(identity='koekit',path=str(repo/'apps/apple/KoeKit'))]}],products=[dict(name='KoeProbeCore',targets=['KoeProbeCore'])],targets=[dict(name='KoeProbeCore',type='regular',dependencies=[{'product':[p,'KoeKit',None,None]} for p in (['KoeDownload','KoeStore'] if consumes_store else ['KoeDownload'])])]),
            'KoeApp':dict(name='KoeApp',dependencies=[{'fileSystem':[dict(identity='koekit',path=str(repo/'apps/apple/KoeKit'))]}],products=[dict(name='KoeAppUI',targets=['KoeAppUI'])],targets=[dict(name='KoeAppUI',type='regular',dependencies=[{'product':['KoeStore','KoeKit',None,None]}])]),
            'KoeKit':dict(name='KoeKit',dependencies=[{'sourceControl':[dict(identity='grdb.swift',location={'remote':[{'urlString':'https://github.com/groue/GRDB.swift.git'}]},requirement={'exact':['7.12.1']})]}],products=[dict(name=p,targets=[p]) for p in ['KoeDownload','KoeStore']],targets=[dict(name='KoeDownload',type='regular',dependencies=[]),dict(name='KoeStore',type='regular',dependencies=[{'byName':['KoeDownload',None]},{'product':['GRDB','GRDB.swift',None,None]}])])}

    def native_metadata_reply(self,argv,repo,descriptions=None,unknown=False):
        if argv[0]=='plutil':
            objects={'main':dict(isa='PBXProject',targets=['target'],packageReferences=['package']), 'target':dict(isa='PBXNativeTarget',name='KoeProbe',productType='com.apple.product-type.application',packageProductDependencies=['product']),
                     'product':dict(isa='XCSwiftPackageProductDependency',productName='KoeProbeCore',package='package'),
                     'package':dict(isa='XCLocalSwiftPackageReference',relativePath=str(repo/'apps/apple/KoeProbe'))}
            if (repo/'apps/apple/KoeApp').is_dir():
                objects['main']['targets'].append('koe');objects['main']['packageReferences'].append('koe-package')
                objects.update({'koe':dict(isa='PBXNativeTarget',name='Koe',productType='com.apple.product-type.application',packageProductDependencies=['koe-product']),
                     'koe-product':dict(isa='XCSwiftPackageProductDependency',productName='KoeAppUI',package='koe-package'),
                     'koe-package':dict(isa='XCLocalSwiftPackageReference',relativePath=str(repo/'apps/apple/KoeApp'))})
            return subprocess.CompletedProcess(argv,0,json.dumps(dict(rootObject='main',objects=objects)),'')
        if argv[:2]==['swift','package'] and 'dump-package' in argv:
            descriptions=descriptions if descriptions is not None else self.native_metadata(repo)
            package=Path(argv[argv.index('--package-path')+1]).name
            return subprocess.CompletedProcess(argv,0,json.dumps({} if unknown else descriptions.get(package,{})),'')
        return None

    def native_consumption_run(self,repo,logs,calls,descriptions,unknown=False):
        base=self.strict_native_run(repo,logs,calls)
        def run(argv,**kw):
            metadata=self.native_metadata_reply(argv,repo,descriptions,unknown)
            if metadata is not None:
                calls.append(argv);return metadata
            if '-resolvePackageDependencies' in argv:
                calls.append(argv)
                # A real empty consumed external graph legitimately creates no
                # generated project lock. Never copy a standalone lock here.
                return subprocess.CompletedProcess(argv,0,'Resolved source packages: local KoeProbe and KoeKit only','')
            return base(argv,**kw)
        return run

    def test_native_empty_consumed_external_graph_does_not_require_unrelated_store_pin(self):
        from check import build_native
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);descriptions=self.native_consumption_fixture(repo,False);logs=repo/'.koe-evidence/native';logs.mkdir(parents=True);calls=[]
            try:argv,_=build_native(repo,logs,self.native_consumption_run(repo,logs,calls,descriptions))
            except ValueError:self.fail('native no-remote consumption rejected by unrelated repository dependency')
            self.assertIn('-disableAutomaticPackageResolution',argv);self.assertIn('-skipPackageUpdates',argv)
            self.assertTrue(any('-resolvePackageDependencies' in a for a in calls))
            self.assertFalse((logs/'project/KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved').exists())

    def test_native_consumed_store_requires_its_real_project_pin(self):
        from check import build_native
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);descriptions=self.native_consumption_fixture(repo,True);logs=repo/'.koe-evidence/native';logs.mkdir(parents=True);calls=[]
            with self.assertRaises(ValueError):build_native(repo,logs,self.native_consumption_run(repo,logs,calls,descriptions))
            self.assertFalse(any(a[0]=='xcodebuild' and 'build' in a for a in calls))

    def test_unknown_consumption_graph_cannot_justify_a_missing_project_pin(self):
        from check import build_native
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);descriptions=self.native_consumption_fixture(repo,False);logs=repo/'.koe-evidence/native';logs.mkdir(parents=True);calls=[]
            with self.assertRaises(ValueError):build_native(repo,logs,self.native_consumption_run(repo,logs,calls,descriptions,unknown=True))
            self.assertFalse(any(a[0]=='xcodebuild' and 'build' in a for a in calls))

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
            metadata=self.native_metadata_reply(argv,repo)
            if metadata is not None:return metadata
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
                from test_ci_environment import synthetic_domain_report
                return subprocess.CompletedProcess(argv,0,synthetic_domain_report(argv,layout="split"),"")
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
                metadata=self.native_metadata_reply(argv,repo)
                if metadata is not None:return metadata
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

    def koe_app_fixture(self,repo):
        self.production_fixture(repo)
        package=repo/"apps/apple/KoeApp";package.mkdir()
        (package/"Package.swift").write_text("// synthetic")
        (package/"Package.resolved").write_text((repo/"apps/apple/KoeProbe/Package.resolved").read_text())

    def koe_app_run(self,repo,logs,calls,*,binary=b"synthetic",identifier="com.anzchy.koe",failure=False,drift=None):
        import plistlib
        base=self.strict_native_run(repo,logs,calls)
        def run(argv,**kwargs):
            if argv[0]=="xcodebuild" and "build" in argv and argv[argv.index("-scheme")+1]=="Koe":
                calls.append(list(argv))
                if not self.supported_xcode_argv(argv) or failure:return subprocess.CompletedProcess(argv,65,"","")
                contents=logs/"derived/Build/Products/Release/koe.app/Contents";(contents/"MacOS").mkdir(parents=True)
                (contents/"Info.plist").write_bytes(plistlib.dumps(dict(CFBundleIdentifier=identifier)))
                (contents/"MacOS/koe").write_bytes(binary)
                if drift:
                    lock=dict(project=logs/"project/KoeProbe.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",source=repo/"apps/apple/KoeApp/Package.resolved")[drift]
                    lock.write_text(lock.read_text().replace("7.12.1","7.12.2"))
                return subprocess.CompletedProcess(argv,0,"","")
            return base(argv,**kwargs)
        return run

    def test_koe_app_is_built_for_release_after_the_unchanged_probe_build(self):
        from check import build_native
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.koe_app_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True);calls=[]
            recorded,evidence=build_native(repo,logs,self.koe_app_run(repo,logs,calls))
            builds=[a for a in calls if a[0]=="xcodebuild" and "build" in a]
            self.assertEqual([(a[a.index("-scheme")+1],a[a.index("-configuration")+1]) for a in builds],[("KoeProbe","Debug"),("Koe","Release")])
            self.assertEqual((recorded,evidence),(builds[0],logs/"app-1.log"))
            self.assertIn("-disableAutomaticPackageResolution",builds[1])
            self.assertTrue((logs/"project/KoeApp").is_symlink())

    def test_koe_app_failure_wrong_identity_or_debug_content_fails_the_native_build(self):
        from check import build_native,DEMO_MARKER,KEYCHAIN_CHECK_OPTION
        for case in (dict(failure=True),dict(identifier="synthetic.other"),dict(binary=b"x"+DEMO_MARKER+b"y"),dict(binary=b"x"+KEYCHAIN_CHECK_OPTION+b"y")):
            with self.subTest(case=case),tempfile.TemporaryDirectory() as temp:
                repo=Path(temp);self.koe_app_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True)
                with self.assertRaises(ValueError):build_native(repo,logs,self.koe_app_run(repo,logs,[],**case))

    def test_koe_build_that_changes_a_lock_is_rejected(self):
        from check import build_native
        for drift in ("project","source"):
            with self.subTest(drift=drift),tempfile.TemporaryDirectory() as temp:
                repo=Path(temp);self.koe_app_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True)
                with self.assertRaisesRegex(ValueError,"PACKAGE_LOCK_PIN_MISMATCH"):build_native(repo,logs,self.koe_app_run(repo,logs,[],drift=drift))

    def test_koe_app_is_resolved_and_its_lock_checked_during_preparation(self):
        from check import prepare_production
        for fault in (None,"missing","drift"):
            with self.subTest(fault=fault),tempfile.TemporaryDirectory() as temp:
                repo=Path(temp);self.koe_app_fixture(repo);logs=repo/"logs";logs.mkdir();resolved=[]
                lock=repo/"apps/apple/KoeApp/Package.resolved"
                if fault=="missing":lock.unlink()
                def run(argv,**kwargs):
                    resolved.append(Path(argv[argv.index("--package-path")+1]).name)
                    if fault=="drift" and resolved[-1]=="KoeApp":lock.write_text(lock.read_text().replace("7.12.1","7.12.2"))
                    return subprocess.CompletedProcess(argv,0,"","")
                if fault:
                    with self.assertRaisesRegex(ValueError,"PACKAGE_LOCK_"):prepare_production(repo,logs,run)
                else:prepare_production(repo,logs,run)
                self.assertEqual(resolved,[] if fault=="missing" else ["KoeKit","KoeCLI","KoeProbe","KoeApp"])

    def test_release_check_looks_for_the_marker_the_demo_really_carries(self):
        from check import DEMO_MARKER
        source=Path(__file__).resolve().parents[4]/"apps/apple/KoeApp/Sources/KoeAppCore/DemoContent.swift"
        self.assertIn('static let marker = "'+DEMO_MARKER.decode()+'"',source.read_text())

    def test_release_check_looks_for_the_real_keychain_check_option(self):
        from check import KEYCHAIN_CHECK_OPTION
        source=Path(__file__).resolve().parents[4]/"apps/apple/KoeApp/Sources/KoeAppCore/KeychainCheck.swift"
        self.assertIn('static let option = "'+KEYCHAIN_CHECK_OPTION.decode()+'"',source.read_text())
        # Swift keeps literals of up to 15 bytes inside the code, where a search would miss them.
        self.assertGreater(len(KEYCHAIN_CHECK_OPTION),15)

    def test_koe_app_tests_are_planned_and_an_incomplete_app_blocks(self):
        tools={n:n for n in ("swift","xcrun","xcodegen","xcodebuild")}
        with tempfile.TemporaryDirectory() as temp:
            repo=Path(temp);self.production_fixture(repo)
            self.assertNotIn("koe-app-tests",[c["name"] for c in plan_checks(repo,"apple",tools=tools)["checks"]])
            (repo/"apps/apple/KoeApp").mkdir()
            self.assertEqual(plan_checks(repo,"apple",tools=tools)["status"],"blocked")
            (repo/"apps/apple/KoeApp/Package.swift").write_text("// synthetic")
            plan=plan_checks(repo,"apple",tools=tools)
            self.assertEqual(plan["status"],"ready")
            self.assertEqual([c["required_domains"] for c in plan["checks"] if c["name"]=="koe-app-tests"],[["KoeAppTests"]])

    def test_missing_or_drifted_project_pin_never_reaches_native_build(self):
        from check import build_native
        for drift in (None,"7.12.2"):
            with self.subTest(drift=drift),tempfile.TemporaryDirectory() as temp:
                repo=Path(temp);self.production_fixture(repo);logs=repo/".koe-evidence/native";logs.mkdir(parents=True);built=[]
                def run(argv,**kw):
                    metadata=self.native_metadata_reply(argv,repo)
                    if metadata is not None:return metadata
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
                elif argv[:2]==["swift","test"]:
                    from test_ci_environment import synthetic_domain_report
                    text=synthetic_domain_report(argv,layout="split")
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
        self.assertTrue(any("tools/ci/ci_plan.py --strict-26" in line for line in runs))
        self.assertFalse(any("check.py --profile apple" in line for line in runs))
        self.assertTrue(any("tools/ci/ci_scope.py classify" in step.get("run","") for step in jobs["inspect"]["steps"]))
        self.assertIn("always()",jobs["final-status"]["if"])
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
