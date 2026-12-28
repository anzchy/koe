"""Pure synthetic xUnit/domain controls; no Swift subprocess is run."""
from pathlib import Path
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'tools/ci'))
from verify_swift_execution import verify_execution
from verify_package_locks import PackageLockFailure

class SwiftDomainExecutionTests(unittest.TestCase):
    def receipt(self,root,domains=('KoeStoreTests','KoeKitTests'),suffix=True):
        requested=root/'execution.xml'
        tree=ET.Element('testsuites')
        for domain in domains:
            suite=ET.SubElement(tree,'testsuite',tests='1',failures='0',errors='0',skipped='0')
            ET.SubElement(suite,'testcase',classname=domain+'.SyntheticSuite',name='one()')
        ET.ElementTree(tree).write(requested.with_name('execution-swift-testing.xml') if suffix else requested)
        return requested
    def test_combined_split_and_literal_or_suffixed_reports_prove_same_domains(self):
        for suffix in (False,True):
            for log in ('◇ Test run started.\n✔ Test run with 2 tests in 2 suites passed',
                        '◇ Test run started.\n✔ Test run with 1 test in 1 suite passed\n◇ Test run started.\n✔ Test run with 1 test in 1 suite passed'):
                with self.subTest(suffix=suffix,split=log.count('started')),tempfile.TemporaryDirectory() as tmp:
                    p=self.receipt(Path(tmp),suffix=suffix)
                    result=verify_execution(log,p,['KoeStoreTests','KoeKitTests'])
                    self.assertEqual(result['domains'],{'KoeStoreTests':1,'KoeKitTests':1})
                    self.assertEqual(result['executed'],2)
    def test_empty_xctest_companion_is_not_an_unexecuted_required_domain(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=self.receipt(Path(tmp));p.write_text('<testsuites><testsuite tests="0"/></testsuites>')
            self.assertTrue(verify_execution('✔ Test run with 2 tests in 2 suites passed',p,['KoeStoreTests','KoeKitTests'])['passed'])
    def test_missing_failed_skipped_miscount_duplicate_unfinished_and_stale_fail_closed(self):
        for fault in ('missing','failed','skipped','disabled','error','count','duplicate','unfinished','stale','zero','spoof','symlink','doctype'):
            with self.subTest(fault=fault),tempfile.TemporaryDirectory() as tmp:
                root=Path(tmp);p=self.receipt(root);actual=root/'execution-swift-testing.xml'
                tree=ET.parse(actual);case=next(tree.getroot().iter('testcase'))
                log='✔ Test run with 2 tests in 2 suites passed'
                if fault=='missing':case.set('classname','OtherTests.SyntheticSuite')
                if fault in ('failed','skipped','disabled','error'):ET.SubElement(case,{'failed':'failure'}.get(fault,fault))
                if fault=='count':next(tree.getroot().iter('testsuite')).set('tests','3')
                if fault=='duplicate':list(tree.getroot().iter('testcase'))[1].attrib.update(case.attrib)
                if fault=='unfinished':log='◇ Test run started.'
                if fault=='zero':log='✔ Test run with 0 tests in 0 suites passed'
                if fault=='spoof':case.set('classname','PrefixKoeStoreTests.SyntheticSuite')
                tree.write(actual)
                if fault=='stale':(root/'old.xml').write_text('<testsuites/>')
                if fault=='symlink':p.symlink_to(actual)
                if fault=='doctype':actual.write_text('<!DOCTYPE testsuites []>'+actual.read_text())
                with self.assertRaises(PackageLockFailure):verify_execution(log,p,['KoeStoreTests','KoeKitTests'])
    def test_cli_domain_is_required_independently_of_shared_domains(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=self.receipt(Path(tmp))
            with self.assertRaises(PackageLockFailure):verify_execution('✔ Test run with 2 tests in 2 suites passed',p,['KoeCLITests'])
        with tempfile.TemporaryDirectory() as tmp:
            p=self.receipt(Path(tmp),('KoeCLITests',))
            self.assertEqual(verify_execution('✔ Test run with 1 test in 1 suite passed',p,['KoeCLITests'])['domains'],{'KoeCLITests':1})
