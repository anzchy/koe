"""Machine-readable proof that filtered Swift Testing actually executed tests."""
from pathlib import Path
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from verify_safety_report import verify_report,ReportFailure


class CommandSafetyReportTests(unittest.TestCase):
    def report(self,text):
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'report.xml';path.write_text(text)
            return verify_report(path)

    def test_completed_matching_cases_are_counted(self):
        self.assertEqual(self.report('<testsuites><testsuite tests="2" failures="0"><testcase classname="KoeTests.CommandSafety" name="rejectDelete()"/><testcase classname="KoeTests.CommandSafety" name="allowRead()"/></testsuite></testsuites>'),2)

    def test_zero_tests_skipped_unrelated_and_failed_reports_rejected(self):
        for text in ('<testsuites/>','<testsuite tests="0"/>',
                     '<testsuite><testcase classname="CommandSafety" name="a"><skipped/></testcase></testsuite>',
                     '<testsuite><testcase classname="CommandSafety" name="a"/><testcase classname="CommandSafety" name="b"><skipped/></testcase></testsuite>',
                     '<testsuite><testcase classname="NotCommandSafety" name="a"/></testsuite>',
                     '<testsuite><testcase classname="CommandSafety" name="a"><failure>synthetic-sensitive-marker</failure></testcase></testsuite>',
                     '<testsuite failures="1"><testcase classname="CommandSafety" name="a"/></testsuite>',
                     '<unknown><testcase classname="CommandSafety" name="a"/></unknown>'):
            with self.subTest(kind=text[:12]):
                with self.assertRaises(ReportFailure):self.report(text)

    def test_malformed_or_missing_report_does_not_pass(self):
        with self.assertRaises(ReportFailure):self.report('not xml synthetic-sensitive-marker')
        with self.assertRaises(ReportFailure):verify_report(Path('/nonexistent-ci-report'))


if __name__=='__main__':unittest.main()
