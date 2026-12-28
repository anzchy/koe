"""Fresh checkout host preparation and fail-closed prerequisite controls (no Swift)."""
import importlib.util
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

CI=Path(__file__).resolve().parents[1]/'tools/ci'
sys.path.insert(0,str(CI))
import prepare_pr46_host as host
import verify_package_locks as pins

class PR46HostPreparationTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.repo=Path(self.temp.name)
        for name in (*host.INPUTS,'apps/apple/KoeKit/Package.swift'):
            path=self.repo/name;path.parent.mkdir(parents=True,exist_ok=True);path.write_text('synthetic source '+path.name)
        self.logs=self.repo/'logs';self.logs.mkdir(mode=0o700)
    def test_actual_two_inputs_are_copied_and_fresh_host_cannot_accept_stale_binary(self):
        path=host.prepare(self.repo)
        for source in host.INPUTS:
            self.assertEqual((path/'Sources/PR46Host'/Path(source).name).read_bytes(),(self.repo/source).read_bytes())
        self.assertFalse((path/'Package.resolved').exists())
        executable=path/'.build/debug/PR46Host';executable.parent.mkdir(parents=True);executable.write_text('stale');executable.chmod(0o700)
        again=host.prepare(self.repo)
        self.assertEqual(again,path);self.assertFalse(executable.exists())
        archives=list(path.parent.glob('.pr46-host-archive-*'));self.assertEqual(len(archives),1)
        self.assertEqual((archives[0]/'.build/debug/PR46Host').read_text(),'stale')
    def test_older_branch_without_helpers_is_unchanged(self):
        for source in host.INPUTS:(self.repo/source).unlink()
        self.assertIsNone(host.prepare(self.repo));self.assertFalse((self.repo/'.koe-evidence').exists())
    def test_partial_sources_fail_before_output_creation(self):
        (self.repo/host.INPUTS[0]).unlink()
        with self.assertRaises(host.HostPreparationFailure):host.prepare(self.repo)
        self.assertFalse((self.repo/'.koe-evidence').exists())
    def test_source_symlink_is_rejected_without_copying_target(self):
        source=self.repo/host.INPUTS[0];source.unlink();source.symlink_to(self.repo/host.INPUTS[1])
        with self.assertRaises(host.HostPreparationFailure):host.prepare(self.repo)
        self.assertFalse((self.repo/'.koe-evidence').exists())
    def test_output_parent_symlink_refused_and_external_sentinel_unchanged(self):
        outside=self.repo/'outside';outside.mkdir();sentinel=outside/'sentinel';sentinel.write_text('unchanged')
        (self.repo/'.koe-evidence').symlink_to(outside,target_is_directory=True)
        with self.assertRaises(host.HostPreparationFailure):host.prepare(self.repo)
        self.assertEqual(sentinel.read_text(),'unchanged');self.assertEqual(list(outside.iterdir()),[sentinel])
    def test_unmarked_output_never_overwritten(self):
        target=self.repo/host.RELATIVE;target.mkdir(parents=True,mode=0o700)
        for path in (self.repo/'.koe-evidence',target.parent):path.chmod(0o700)
        sentinel=target/'sentinel';sentinel.write_text('preserved')
        with self.assertRaises(host.HostPreparationFailure):host.prepare(self.repo)
        self.assertEqual(sentinel.read_text(),'preserved')
    def test_build_order_own_pin_and_strict_flags(self):
        calls=[]
        def run(argv,**kwargs):
            calls.append(argv);path=Path(argv[argv.index('--package-path')+1])
            if argv[1]=='package':
                (path/'Package.resolved').write_text(json.dumps({'version':3,'originHash':'1'*64,'pins':[{'identity':'grdb.swift','kind':'remoteSourceControl','location':pins.LOCATION,'state':{'version':pins.VERSION,'revision':pins.REVISION}}]}))
            else:
                binary=path/'.build/debug/PR46Host';binary.parent.mkdir(parents=True);binary.write_text('fake build adapter only');binary.chmod(0o700)
            return types.SimpleNamespace(returncode=0,stdout='',stderr='')
        with patch.object(pins,'verify_production_locks',return_value=True):
            result=host.build_host(self.repo,self.logs,run,('--cache-path','synthetic-cache'))
        self.assertEqual([c[1] for c in calls],['package','build'])
        self.assertEqual(result,calls[1]);self.assertIn('--disable-automatic-resolution',result)
        self.assertIn('-enable-testing',result);self.assertIn('-strict-concurrency=complete',result)
    def test_resolve_failure_never_builds_or_accepts_stale_binary(self):
        calls=[]
        def run(argv,**kwargs):calls.append(argv);return types.SimpleNamespace(returncode=1,stdout='sensitive synthetic diagnostic',stderr='')
        with patch.object(pins,'verify_production_locks',return_value=True):
            with self.assertRaises(host.HostPreparationFailure):host.build_host(self.repo,self.logs,run)
        self.assertEqual(len(calls),1);self.assertFalse((self.repo/host.RELATIVE/'.build/debug/PR46Host').exists())
    def test_pin_drift_refuses_build_even_after_resolve_success(self):
        calls=[]
        def run(argv,**kwargs):
            calls.append(argv);path=Path(argv[argv.index('--package-path')+1])
            (path/'Package.resolved').write_text('{"version":3,"pins":[]}')
            return types.SimpleNamespace(returncode=0,stdout='',stderr='')
        with patch.object(pins,'verify_production_locks',return_value=True):
            with self.assertRaises(pins.PackageLockFailure):host.build_host(self.repo,self.logs,run)
        self.assertEqual(len(calls),1)
    def test_missing_binary_after_success_is_not_build_success(self):
        def run(argv,**kwargs):return types.SimpleNamespace(returncode=0,stdout='',stderr='')
        with patch.object(pins,'verify_production_locks',return_value=True),patch.object(pins,'verify_lock',return_value=True):
            with self.assertRaises(host.HostPreparationFailure):host.build_host(self.repo,self.logs,run)


class PR46CheckerPrerequisiteTests(unittest.TestCase):
    setUp=PR46HostPreparationTests.setUp
    checker_path=Path(__file__).resolve().parents[1]/'.agents/skills/koe-delegator/scripts/check.py'
    def checker(self):
        scripts=Path(__file__).resolve().parents[1]/'.agents/skills/koe-delegator/scripts'
        sys.path.insert(0,str(scripts))
        spec=importlib.util.spec_from_file_location('pr46_check_candidate',self.checker_path)
        module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
        return module
    def check_run(self, disposition):
        check=self.checker();calls=[]
        def run(argv,**kwargs):
            calls.append(argv)
            code=0;output=''
            if argv[0]=='git':output='a'*40
            elif argv[:2]==['swift','package']:
                if disposition=='resolve_failure':code=1
                else:
                    root=Path(argv[argv.index('--package-path')+1])
                    (root/'Package.resolved').write_text(json.dumps({'version':3,'originHash':'2'*64,'pins':[{'identity':'grdb.swift','kind':'remoteSourceControl','location':pins.LOCATION,'state':{'version':pins.VERSION,'revision':pins.REVISION}}]}))
            elif argv[:2]==['swift','build']:
                if disposition=='build_failure':code=1
                else:
                    binary=self.repo/host.RELATIVE/'.build/debug/PR46Host';binary.parent.mkdir(parents=True);binary.write_text('synthetic tool adapter');binary.chmod(0o700)
            elif argv[:2]==['swift','test']:output='Test run with 1 test in 0.01 seconds passed.\n'
            return types.SimpleNamespace(returncode=code,stdout=output,stderr='')
        plan=dict(repo=str(self.repo),status='ready',apple='not_applicable',profile='apple',issues=[],checks=[dict(name='koekit-tests',argv=['swift','test','--package-path','apps/apple/KoeKit'],count='swift')])
        result=check.real_run(plan,run=run,log_root=self.repo/'.koe-evidence/check-run')
        return calls,result
    def test_standard_checker_runs_real_host_prerequisite_before_full_tests(self):
        calls,result=self.check_run('success')
        self.assertEqual([c[1] for c in calls if c[0]=='swift'],['package','build','test'])
        row=next(r for r in result['checks'] if r['name']=='pr46-host-build')
        self.assertEqual((row['status'],row['kind'],row['test_count']),('passed','build',0))
    def test_standard_checker_resolve_failure_blocks_full_tests(self):
        calls,result=self.check_run('resolve_failure')
        self.assertFalse(any(c[:2]==['swift','test'] for c in calls))
        row=next(r for r in result['checks'] if r['name']=='pr46-host-build')
        self.assertEqual((row['status'],row['kind'],row['test_count']),('blocked','build',0))
    def test_standard_checker_build_failure_blocks_full_tests(self):
        calls,result=self.check_run('build_failure')
        self.assertFalse(any(c[:2]==['swift','test'] for c in calls))
        self.assertEqual(result['status'],'failed')

class PR46AppleEntryTests(unittest.TestCase):
    def test_actual_apple_entry_prepares_host_before_shared_tests_and_does_not_ignore_failure(self):
        path=Path(__file__).resolve().parents[1]/'tools/ci/apple_ci.sh'
        text=path.read_text()
        marker='run_captured pr46-host-build'
        self.assertIn(marker,text)
        self.assertLess(text.index(marker),text.index('run_captured shared-macos-tests'))
        line=next(line for line in text.splitlines() if marker in line)
        self.assertIn('|| fail PR46_HOST_PREREQUISITE_FAILED',line)
        self.assertIn('--build',line)

if __name__=='__main__':unittest.main()
