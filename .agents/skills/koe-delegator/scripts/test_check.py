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
