import copy
import unittest
from preflight import validate_snapshot

PLAN = dict(task_id="T1", pane="w2:p1", terminal="term_a", cwd="/tmp/repo",
            branch="task/a", head="a"*40, write_set=["src/a.py"],
            shared_files=[], owners={}, required_tools=["python3"], requires_app_build=False)
SNAP = dict(agent=dict(pane_id="w2:p1",terminal_id="term_a",foreground_cwd="/tmp/repo",
                      agent_status="idle"), git=dict(root="/tmp/repo",branch="task/a",head="a"*40,dirty=[]),
            tools={"python3":True}, packages=[], capabilities={})

class Preflight(unittest.TestCase):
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

if __name__=="__main__":unittest.main()
