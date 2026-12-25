import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from reports import ReportError, load_artifact, public_summary, validate_report

BASE, HEAD, DIGEST = "a"*40, "b"*40, "c"*64


def report(kind="automatic"):
    value = dict(schema=1, task_id="task-12", attempt="r1", base=BASE, head=HEAD, kind=kind, status="PASS")
    if kind == "automatic":
        value["checks"] = [dict(id="swift", status="PASS", exit_code=0, test_count=3, skipped=0, artifact_sha256=DIGEST)]
    if kind == "audit": value.update(reviewer="opus-auditor", artifact_sha256=DIGEST)
    return value


class Reports(unittest.TestCase):
    def test_fixed_public_fields(self):
        value = public_summary(report())
        self.assertEqual(value["tests"], 3)
        self.assertEqual(set(value), {"schema","kind","status","checks","tests","skipped","criteria","pending"})
        self.assertNotIn("task-12", json.dumps(value))

    def test_sensitive_extra_fields_rejected(self):
        for field in ("auth_key","device_id","path","command","message","recording"):
            value=report(); value[field]="sensitive-marker"
            with self.assertRaises(ReportError): public_summary(value)

    def test_stale_rejected(self):
        with self.assertRaises(ReportError): validate_report(report(), {"head":"f"*40})

    def test_false_check_pass_rejected(self):
        for key,val in (("status","FAIL"),("exit_code",1),("test_count",0),("skipped",1),("test_count",True)):
            value=report(); value["checks"][0][key]=val
            with self.assertRaises(ReportError): validate_report(value)

    def test_coverage_exact_and_not_duplicated(self):
        value=report(); value["coverage"]=dict(total=9,parsed=9,ranges=[[1,5],[6,9]])
        self.assertEqual(public_summary(value)["coverage"]["parsed"],9)
        for coverage in (dict(total=9,parsed=8,ranges=[[1,5],[6,9]]),dict(total=9,parsed=9,ranges=[[1,5],[5,9]]),dict(total=9,parsed=9,ranges=[[1,4],[6,9]])):
            value["coverage"]=coverage
            with self.assertRaises(ReportError): validate_report(value)

    def test_pending_device_not_upgraded(self):
        value=report("device");value["status"]="PENDING"
        value["criteria"]=[dict(id="same-source",status="PENDING",kind="device",artifact_sha256=DIGEST)]
        self.assertEqual(public_summary(value)["pending"],1)

    def test_actual_digest_and_symlink(self):
        with tempfile.TemporaryDirectory() as t:
            p=Path(t)/"report.json"; p.write_text(json.dumps(report()))
            expected=dict(task_id="task-12",attempt="r1",base=BASE,head=HEAD)
            digest=hashlib.sha256(p.read_bytes()).hexdigest()
            self.assertEqual(load_artifact(p,expected,digest)[1],digest)
            p.write_text(json.dumps(dict(report(),status="FAIL")))
            with self.assertRaises(ReportError):load_artifact(p,expected,digest)
            link=Path(t)/"link";link.symlink_to(p)
            with self.assertRaises(ReportError):load_artifact(link,expected)

    def test_empty_automatic_pass_rejected(self):
        value=report();value["checks"]=[]
        with self.assertRaises(ReportError):validate_report(value)





class CheckAdapter(unittest.TestCase):
    def actual_receipt(self, root, count=3):
        import subprocess
        from check import real_run, attach_receipts
        plan=dict(schema=1,profile="skills",repo=str(root),status="ready",issues=[],
                  apple="not_applicable",checks=[dict(name="delegator-tests",argv=["synthetic-tests"],count="python")])
        def run(args, **kwargs):
            if args[:3]==["git","rev-parse","HEAD"]:
                return subprocess.CompletedProcess(args,0,HEAD+"\n","")
            return subprocess.CompletedProcess(args,0,f"Ran {count} tests in 0.1s\n\nOK\nprivate-marker /Users/private-owner/not-public","")
        return attach_receipts(real_run(plan,run=run),"task-12","r1")

    def test_check_receipt_reads_actual_log_and_redacts(self):
        from reports import from_checks,write_report
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);raw=self.actual_receipt(root)
            value=from_checks(raw,root,"task-12","r1",BASE,HEAD)
            public=json.dumps(public_summary(value))
            self.assertNotIn("private-marker",public)
            self.assertNotIn("/Users",public)
            self.assertNotIn("command",public)
            self.assertEqual(value["checks"][0]["test_count"],3)
            out=write_report(root,".koe-evidence/results/report.json",value)
            self.assertEqual(out.stat().st_mode & 0o777,0o600)

    def test_altered_real_log_rejected(self):
        from reports import from_checks
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);raw=self.actual_receipt(root)
            (root/raw["checks"][0]["evidence"]).write_text("different")
            with self.assertRaises(ReportError):from_checks(raw,root,"task-12","r1",BASE,HEAD)

    def test_wrong_task_and_test_count_rejected(self):
        from reports import from_checks
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);raw=self.actual_receipt(root)
            with self.assertRaises(ReportError):from_checks(raw,root,"task-13","r1",BASE,HEAD)
            raw["checks"][0]["executed"]=9
            raw["trusted_checks"]["delegator-tests"]["executed"]=9
            with self.assertRaises(ReportError):from_checks(raw,root,"task-12","r1",BASE,HEAD)

    def test_private_output_escape_rejected(self):
        from reports import write_report
        with tempfile.TemporaryDirectory() as t:
            root=Path(t)
            with self.assertRaises(ReportError):write_report(root,"../outside.json",report())
            with self.assertRaises(ReportError):write_report(root,"public.json",report())
            (root/".koe-evidence").symlink_to(Path(t).parent)
            with self.assertRaises(ReportError):write_report(root,".koe-evidence/out.json",report())


if __name__=="__main__":unittest.main()
