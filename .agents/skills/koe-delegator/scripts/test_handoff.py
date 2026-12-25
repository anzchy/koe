import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT=Path(__file__).with_name('handoff.py')
spec=importlib.util.spec_from_file_location('handoff',SCRIPT)
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)

def sha(path):return hashlib.sha256(path.read_bytes()).hexdigest()

class Handoff(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.repo=Path(self.temp.name)/'actual';self.repo.mkdir()
        def git(*args):return subprocess.check_output(['git','-C',str(self.repo),*args],text=True).strip()
        self.git=git
        git('init','-q');git('config','user.name','Synthetic');git('config','user.email','synthetic@example.invalid')
        (self.repo/'.gitignore').write_text('.evidence/\n')
        (self.repo/'module.py').write_text('value = 1\n')
        git('add','.gitignore','module.py');git('commit','-qm','baseline')
        self.base=git('rev-parse','HEAD')
        (self.repo/'module.py').write_text('value = 2\n')
        git('add','module.py');git('commit','-qm','implementation')
        self.head=git('rev-parse','HEAD');branch=git('branch','--show-current')
        (self.repo/'.evidence').mkdir();self.log=self.repo/'.evidence/check.json'
        self.log.write_text(json.dumps(dict(task_id='task27',head=self.head,exit_code=0,count=3)))
        self.source=dict(session='koe',pane='w2:p1',terminal='term_synthetic',cwd=str(self.repo),branch=branch)
        self.check=dict(id='unit',status='PASS',command=['python3','-m','unittest'],exit_code=0,evidence='.evidence/check.json',sha256=sha(self.log))
        self.report=dict(schema=1,task_id='task27',attempt='r1',base=self.base,head=self.head,source=self.source,
            write_set=[dict(path='module.py',sha256=sha(self.repo/'module.py'))],checks=[self.check],
            acceptance=dict(scope='offline',required=['unit','hardware'],satisfied=['unit'],pending=['hardware']))
        self.expected=dict(task_id='task27',attempt='r1',base=self.base,head=self.head,source=copy.deepcopy(self.source),
            write_paths=['module.py'],required_checks=['unit'],trusted_checks={'unit':copy.deepcopy(self.check)},
            acceptance_scope='offline',required_acceptance=['unit','hardware'])
        self.expected['trusted_checks']['unit'].update(task_id='task27',attempt='r1',head=self.head,executed=3,skipped=0)
    def valid(self):return m.validate_handoff(self.report,self.expected,self.repo)
    def test_empty_required_checks_cannot_pass_even_with_receipts(self):
        self.expected['required_checks']=[]
        with self.assertRaises(m.HandoffError):self.valid()
    def test_empty_checks_and_receipts_cannot_establish_code_ready(self):
        self.expected['required_checks']=[]
        self.expected['trusted_checks']={}
        self.report['checks']=[]
        with self.assertRaises(m.HandoffError):self.valid()
    def test_nonempty_required_checks_with_empty_receipts_are_rejected(self):
        self.expected['trusted_checks']={}
        self.report['checks']=[]
        with self.assertRaises(m.HandoffError):self.valid()
    def test_independent_receipt_cannot_skip_or_have_zero_tests(self):
        trusted=self.expected['trusted_checks']['unit']
        for field,value in [('executed',0),('skipped',1),('head',self.base),('attempt','r0')]:
            original=trusted[field];trusted[field]=value
            with self.assertRaises(m.HandoffError):self.valid()
            trusted[field]=original
    def test_actual_tree_and_independent_receipt(self):
        result=self.valid();self.assertTrue(result['code_ready']);self.assertFalse(result['acceptance_ready'])
        self.assertEqual(result['pending_acceptance'],['hardware'])
    def test_report_pass_without_independent_check_is_not_proof(self):
        self.expected['trusted_checks']={}
        with self.assertRaises(m.HandoffError):self.valid()
    def test_current_head_and_round_must_match(self):
        for key,value in [('head',self.base),('attempt','r0'),('task_id','task28')]:
            report=copy.deepcopy(self.report);report[key]=value
            with self.assertRaises(m.HandoffError):m.validate_handoff(report,self.expected,self.repo)
        (self.repo/'another.py').write_text('value=3\n');self.git('add','another.py');self.git('commit','-qm','later')
        with self.assertRaises(m.HandoffError):self.valid()
    def test_mirror_cannot_substitute_actual_checkout(self):
        self.report['source']=dict(self.source,cwd=str(self.repo.parent/'mirror'))
        self.expected['source']=copy.deepcopy(self.report['source'])
        with self.assertRaises(m.HandoffError):self.valid()
    def test_branch_change_rejected(self):
        self.git('checkout','-qb','other')
        with self.assertRaises(m.HandoffError):self.valid()
    def test_unreported_work_and_modified_bytes_rejected(self):
        (self.repo/'unexpected.py').write_text('unexpected=1\n')
        with self.assertRaises(m.HandoffError):self.valid()
        (self.repo/'unexpected.py').unlink();(self.repo/'module.py').write_text('value=99\n')
        with self.assertRaises(m.HandoffError):self.valid()
    def test_write_allowlist_and_duplicate_manifest(self):
        self.expected['write_paths']=['other.py']
        with self.assertRaises(m.HandoffError):self.valid()
        self.expected['write_paths']=['module.py'];self.report['write_set']*=2
        with self.assertRaises(m.HandoffError):self.valid()
    def test_changed_or_missing_receipt_bytes_rejected(self):
        self.log.write_text('fake PASS\n')
        with self.assertRaises(m.HandoffError):self.valid()
        self.log.unlink()
        with self.assertRaises(m.HandoffError):self.valid()
    def test_failure_skip_zero_tests_cannot_be_relabeled(self):
        self.report['checks'][0]['exit_code']=1
        with self.assertRaises(m.HandoffError):self.valid()
        self.report['checks'][0]['exit_code']=0;self.report['checks'][0]['status']='SKIP'
        with self.assertRaises(m.HandoffError):self.valid()
        self.report['checks']=[]
        with self.assertRaises(m.HandoffError):self.valid()
    def test_no_env_or_outside_or_symlink_reads(self):
        for path in ['.env','../outside','/etc/passwd','a/../module.py']:
            report=copy.deepcopy(self.report);report['write_set']=[dict(path=path,sha256='0'*64)]
            expected=copy.deepcopy(self.expected);expected['write_paths']=['*']
            with self.assertRaises(m.HandoffError):m.validate_handoff(report,expected,self.repo)
        (self.repo/'alias').symlink_to(self.repo/'module.py')
        self.report['write_set']=[dict(path='alias',sha256=sha(self.repo/'module.py'))];self.expected['write_paths']=['*']
        with self.assertRaises(m.HandoffError):self.valid()
    def test_device_and_offline_scope_cannot_substitute(self):
        self.report['acceptance']['scope']='device'
        with self.assertRaises(m.HandoffError):self.valid()
    def test_required_acceptance_cannot_disappear(self):
        self.report['acceptance']['required']=['unit'];self.report['acceptance']['pending']=[]
        with self.assertRaises(m.HandoffError):self.valid()
    def test_deleted_file_tombstone(self):
        (self.repo/'module.py').unlink()
        self.report['write_set'][0]['sha256']=None
        self.assertTrue(self.valid()['code_ready'])

if __name__=='__main__':unittest.main()
