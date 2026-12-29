"""Host fixture validates Swift Testing reporting, not product/platform acceptance."""
from pathlib import Path
import shutil
import subprocess
import os
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from run_command_safety import run_safety
from verify_safety_report import ReportFailure
from apple_environment import tool_environment


@unittest.skipUnless(sys.platform=='darwin' and shutil.which('swift'),'host Swift reporting fixture requires Swift')
class SwiftReportingIntegrationTests(unittest.TestCase):
    def run_fixture(self,root):
        compiler=Path(subprocess.check_output(['xcrun','--find','swiftc'],text=True,env=tool_environment()).strip()).resolve()
        developer=next(p for p in compiler.parents if p.name=='Developer' and (p/'Toolchains').is_dir())
        with patch.dict(os.environ,{'DEVELOPER_DIR':str(developer)}):
            return run_safety(root,disable_manifest_sandbox=True)
    def fixture(self,root,name,body):
        (root/'Tests/ProbeTests').mkdir(parents=True)
        (root/'Package.swift').write_text('// swift-tools-version: 6.0\nimport PackageDescription\nlet package=Package(name:"CIReportProbe",targets:[.testTarget(name:"ProbeTests")])\n')
        (root/'Tests/ProbeTests/Probe.swift').write_text('import Testing\n@Suite struct '+name+' { @Test func check() { '+body+' } }\n')

    def test_real_filtered_swift_testing_count_and_no_match_failure(self):
        with tempfile.TemporaryDirectory(prefix='koe-ci-report-') as temp:
            root=Path(temp);self.fixture(root,'CommandSafety','#expect(true)')
            self.assertEqual(self.run_fixture(root),1)
        with tempfile.TemporaryDirectory(prefix='koe-ci-report-') as temp:
            root=Path(temp);self.fixture(root,'DifferentSuite','#expect(true)')
            with self.assertRaises(ReportFailure):self.run_fixture(root)

    def test_real_failed_test_has_redacted_failure(self):
        with tempfile.TemporaryDirectory(prefix='koe-ci-report-') as temp:
            root=Path(temp);self.fixture(root,'CommandSafety','#expect(false)')
            with self.assertRaises(ReportFailure) as caught:self.run_fixture(root)
            self.assertEqual(str(caught.exception),'COMMAND_SAFETY_TEST_PROCESS_FAILED')

    def test_local_filesystem_dependency_needs_no_remote_resolution(self):
        with tempfile.TemporaryDirectory(prefix='koe-ci-local-dependency-') as temp:
            root=Path(temp)/'Probe';self.fixture(root,'CommandSafety','#expect(true)')
            dependency=Path(temp)/'FixtureDependency'
            (dependency/'Sources/FixtureDependency').mkdir(parents=True)
            (dependency/'Sources/FixtureDependency/Value.swift').write_text('public let syntheticValue = 1\n')
            (dependency/'Package.swift').write_text('// swift-tools-version: 6.0\nimport PackageDescription\nlet package=Package(name:"FixtureDependency",products:[.library(name:"FixtureDependency",targets:["FixtureDependency"])],targets:[.target(name:"FixtureDependency")])\n')
            (root/'Package.swift').write_text('// swift-tools-version: 6.0\nimport PackageDescription\nlet package=Package(name:"CIReportProbe",dependencies:[.package(path:"../FixtureDependency")],targets:[.testTarget(name:"ProbeTests",dependencies:["FixtureDependency"])])\n')
            self.assertEqual(self.run_fixture(root),1)


class SwiftMultiProductReportTests(unittest.TestCase):
    def checker(self):
        scripts=ROOT/'.agents/skills/koe-delegator/scripts'
        if str(scripts) not in sys.path:sys.path.insert(0,str(scripts))
        import check
        return check

    def report(self,first='18',state='passed',extra=''):
        return ('◇ Test run started.\n'+extra+'\n✔ Test run with '+first+' tests in 2 suites '+state+' after 0.1 seconds.\n'
                '◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed after 0.2 seconds.')

    def test_target26_combined_and_local_split_have_same_execution_total(self):
        combined='◇ Test run started.\n✔ Test run with 233 tests in 66 suites passed after 1.0 seconds.'
        self.assertEqual(self.checker().counts('swift',combined),(233,0))
        self.assertEqual(self.checker().counts('swift',self.report()),(233,0))
        # Domain completeness is a separate selected/structured execution gate,
        # not inference that a successful framework summary implies two domains.

    def test_two_real_product_summaries_aggregate_instead_of_last_only(self):
        self.assertEqual(self.checker().counts('swift',self.report()),(233,0))

    def test_any_zero_failed_disabled_product_is_not_success(self):
        checker=self.checker()
        for report in (self.report('0'),self.report(state='failed'),self.report(extra='➜ Test synthetic() skipped: synthetic-only')):
            with self.subTest(kind=report.splitlines()[1][:12]):self.assertFalse(checker.checked_count('swift',report))


if __name__=='__main__':unittest.main()
