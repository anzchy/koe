from pathlib import Path
import copy
import unittest
import json
import subprocess
from unittest.mock import patch
from preflight import validate_snapshot,collect

PLAN = dict(task_id="T1", pane="w2:p1", terminal="term_a", cwd="/tmp/repo",
            branch="task/a", head="a"*40, write_set=["src/a.py"],
            shared_files=[], owners={}, required_tools=["python3"], requires_app_build=False)
SNAP = dict(agent=dict(pane_id="w2:p1",terminal_id="term_a",foreground_cwd="/tmp/repo",
                      agent_status="idle"), git=dict(root="/tmp/repo",branch="task/a",head="a"*40,dirty=[]),
            tools={"python3":True}, packages=[], capabilities={})

class Preflight(unittest.TestCase):
    def audit_plan(self):
        return dict(PLAN,read_only=True,write_set=[],read_strategy="git_objects",
            subject={"cwd":"/tmp/subject","base":"b"*40,"head":"c"*40})

    def audit_snapshot(self):
        return dict(copy.deepcopy(SNAP),subject={"cwd":str(Path("/tmp/subject").resolve()),"base":"b"*40,
            "head":"c"*40,"base_exists":True,"head_exists":True,"is_ancestor":True})

    def test_read_only_audit_has_empty_write_set_and_no_build_requirement(self):
        plan=self.audit_plan();plan["requires_app_build"]=True
        snap=self.audit_snapshot();snap["git"]["dirty"]=["business.swift"]
        snap["packages"]=[dict(path="Package.swift",missing=["KoeDownload"])]
        self.assertEqual(validate_snapshot(plan,snap)["status"],"ready")

    def test_read_only_cannot_smuggle_writes(self):
        plan=self.audit_plan();plan["write_set"]=["src/a.py"]
        self.assertEqual(validate_snapshot(plan,self.audit_snapshot())["status"],"blocked")

    def test_read_only_requires_git_object_boundary(self):
        plan=self.audit_plan();plan.pop("read_strategy")
        self.assertEqual(validate_snapshot(plan,self.audit_snapshot())["status"],"blocked")

    def test_subject_object_mismatch_blocks_audit(self):
        snap=self.audit_snapshot();snap["subject"]["head_exists"]=False
        self.assertEqual(validate_snapshot(self.audit_plan(),snap)["status"],"blocked")

    def test_app_audit_collects_only_source_and_fixed_git_objects(self):
        plan=self.audit_plan();plan["cwd"]=str(Path(plan["cwd"]).resolve());plan["requires_app_build"]=True
        calls=[]
        def run(argv,**kwargs):
            calls.append(argv)
            if argv[0]=="herdr":
                value=dict(SNAP["agent"],foreground_cwd=plan["cwd"])
                return subprocess.CompletedProcess(argv,0,json.dumps({"result":{"agent":value}}),"")
            self.assertEqual(argv[0],"git")
            if argv[2]==plan["cwd"]:
                if argv[3:]==["rev-parse","--show-toplevel"]:out=plan["cwd"]
                elif argv[3:]==["rev-parse","HEAD"]:out=plan["head"]
                elif argv[3:]==["branch","--show-current"]:out=plan["branch"]
                else:out=" M business.swift\n"
            else:
                self.assertIn(argv[3],{"cat-file","merge-base"});out=""
            return subprocess.CompletedProcess(argv,0,out,"")
        def which(tool):
            self.assertEqual(tool,"python3");return "/usr/bin/python3"
        with patch("preflight.package_requirements",side_effect=AssertionError("audit cannot read build manifests")):
            snap=collect(plan,run=run,which=which)
        report=validate_snapshot(plan,snap)
        self.assertEqual(report["status"],"ready")
        self.assertEqual(report["preserved_dirty_count"],1)
        self.assertEqual(plan["write_set"],[])
        self.assertFalse(any(a[0] in {"swift","xcrun","xcodebuild","xcodegen"} for a in calls))

    def test_good_snapshot_ready(self):
        self.assertEqual(validate_snapshot(PLAN,SNAP)["status"],"ready")
    def test_wrong_branch_is_not_ready(self):
        snap=copy.deepcopy(SNAP);snap["git"]["branch"]="master"
        self.assertEqual(validate_snapshot(PLAN,snap)["status"],"blocked")
    def test_wrong_head_is_not_ready(self):
        snap=copy.deepcopy(SNAP);snap["git"]["head"]="b"*40
        self.assertEqual(validate_snapshot(PLAN,snap)["status"],"blocked")
    def test_terminal_replacement(self):
        snap=copy.deepcopy(SNAP);snap["agent"]["terminal_id"]="term_new"
        self.assertEqual(validate_snapshot(PLAN,snap)["status"],"blocked")
    def test_missing_tool(self):
        snap=copy.deepcopy(SNAP);snap["tools"]["python3"]=False
        self.assertEqual(validate_snapshot(PLAN,snap)["status"],"blocked")
    def test_shared_owner_required(self):
        plan=copy.deepcopy(PLAN);plan["shared_files"]=["Package.swift"]
        self.assertEqual(validate_snapshot(plan,SNAP)["status"],"blocked")
    def test_swift_write_cannot_omit_build_capability_requirement(self):
        plan=copy.deepcopy(PLAN);plan["write_set"]=["apps/apple/KoeProbe/Core/New.swift"]
        self.assertEqual(validate_snapshot(plan,SNAP)["status"],"blocked")

    def test_unknown_build_capability_blocks(self):
        plan=copy.deepcopy(PLAN);plan["requires_app_build"]=True
        self.assertEqual(validate_snapshot(plan,SNAP)["status"],"blocked")
    def test_unowned_dirty_file_blocks(self):
        snap=copy.deepcopy(SNAP);snap["git"]["dirty"]=["other.py"]
        self.assertEqual(validate_snapshot(PLAN,snap)["status"],"blocked")
    def test_missing_package_product_blocks(self):
        snap=copy.deepcopy(SNAP);snap["packages"]=[dict(path="Package.swift",missing=["KoeDownload"])]
        self.assertEqual(validate_snapshot(PLAN,snap)["status"],"blocked")

class Schema(unittest.TestCase):
    def test_supported_fields_are_typed_before_collection(self):
        from preflight import validate_plan_schema,PlanSchemaError
        cases=[("session",None),("required_tools",None),("required_tools",[{}]),
            ("required_products",{}),("owners",[]),("owners",{"src/a.py":None}),
            ("owners",{"src/a.py":[7]}),("shared_files",[{}]),
            ("other_writes",{"T9":None}),("other_writes",{"T9":[7]}),
            ("allowed_dirty",None),("allowed_dirty",["../escape"]),
            ("build_executor",[]),("requires_app_build",1),("read_only","yes"),
            ("subject",None),("subject",{"cwd":"/tmp/x","base":None,"head":"b"*40}),
            ("repo_path",7),("read_strategy",[]),("cwd",None),("pane",7),
            ("terminal",[]),("task_id",7),("head",None),("branch",[])]
        for key,value in cases:
            with self.subTest(key=key,value=value):
                plan=copy.deepcopy(PLAN);plan[key]=value
                with self.assertRaises(PlanSchemaError):validate_plan_schema(plan)
                self.assertEqual(validate_snapshot(plan,SNAP)["status"],"blocked")
                with self.assertRaises(PlanSchemaError):collect(plan,run=lambda *a,**kw:self.fail("tool invoked"))

if __name__=="__main__":unittest.main()
