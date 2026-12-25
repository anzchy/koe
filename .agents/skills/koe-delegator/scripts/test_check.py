import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from check import plan_checks,checked_count,real_run,attach_receipts
from preflight import package_requirements
class Checks(unittest.TestCase):
    def test_ci_routes_real_apple_sources_to_probe_and_app_checks(self):
        workflow=Path(__file__).resolve().parents[4]/".github/workflows/koe-delegator.yml"
        jobs=json.loads(workflow.read_text())["jobs"]
        self.assertIn("needs.inspect.outputs.apple",jobs["apple-probe"]["if"])
        runs=[step.get("run","") for step in jobs["apple-probe"]["steps"]]
        self.assertTrue(any("--profile apple --strict-26" in line for line in runs))
        self.assertTrue(any("--profile skills" in step.get("run","") for step in jobs["inspect"]["steps"]))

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
