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

class PR46ShellApplicabilityTests(unittest.TestCase):
    """Run the actual shell with synthetic tools; never execute native Swift."""
    def run_case(self, source_kind, bootstrap=True, helper_code=0, *, retention='absent', query_dependency=None):
        import subprocess
        root_repo=Path(__file__).resolve().parents[1]
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            spec=importlib.util.spec_from_file_location('pr46_legacy_fixture',root_repo/'tests/test_ci_workflow.py')
            legacy=importlib.util.module_from_spec(spec);spec.loader.exec_module(legacy)
            environment,calls=legacy.AppleScriptOrchestrationTests().fixture(root)
            # Keep the production relative layout: apple_ci.sh locates the real
            # retention query through tools/ci/../../.agents. Every copy stays
            # inside this TemporaryDirectory, including its import closure.
            ci=root/'tools/ci';ci.mkdir(parents=True)
            for name in ('apple_ci.sh','verify_package_locks.py','replay_summary.py','verify_swift_execution.py',
                         'native_package_graph.py','prepare_pr46_host.py','ci_timing.py','delivery_policy.py'):
                (ci/name).write_bytes((root_repo/'tools/ci'/name).read_bytes())
            scripts=root/'.agents/skills/koe-delegator/scripts';scripts.mkdir(parents=True)
            for name in ('check.py','preflight.py'):
                (scripts/name).write_bytes((root_repo/'.agents/skills/koe-delegator/scripts'/name).read_bytes())
            if query_dependency=='missing':(ci/'native_package_graph.py').unlink()
            elif query_dependency=='damaged':(ci/'native_package_graph.py').write_text('raise ImportError("synthetic damaged query dependency")\n')
            elif query_dependency is not None:raise ValueError('unknown query dependency fixture')
            if retention not in ('absent','present','missing-source','undeclared'):raise ValueError('unknown retention fixture')
            if retention in ('present','missing-source'):
                with (root/'apps/apple/KoeKit/Package.swift').open('a') as stream:
                    stream.write('\n.executableTarget(name: "RetentionProcessHarness", dependencies: [])\n')
            if retention in ('present','undeclared'):
                helper=root/'apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift'
                helper.parent.mkdir(parents=True);helper.write_text('// isolated synthetic input; never compiled\n')
            for index,name in enumerate(host.INPUTS):
                path=root/name
                if source_kind=='absent' or (source_kind=='partial' and index==1) or (source_kind=='partial-host' and index==0):continue
                path.parent.mkdir(parents=True,exist_ok=True)
                if source_kind in ('symlink','dangling') and index==0:
                    target=root/('missing' if source_kind=='dangling' else 'synthetic-target')
                    if source_kind=='symlink':target.write_text('synthetic input')
                    path.symlink_to(target)
                else:path.write_text('synthetic tracked input')
            # Approved interpreter adapter avoids the unrelated system Python
            # SDK locator. The host CLI alone is mocked; its module remains a
            # real importable dependency of check.py. Retention queries execute
            # the copied production source with the actual dependency closure.
            # Missing/linked bootstrap controls are injected AFTER that query:
            # this dependency is needed during import, but must be unsafe at
            # the later host guard being tested. No earlier import failure can
            # stand in for that guard.
            adapter=root/'bin/python3'
            adapter.write_text('#!'+sys.executable+'\nimport os,sys,json,subprocess\nfrom pathlib import Path\n'
                'if "--requires-retention-helper" in sys.argv:\n'
                ' code=subprocess.call([sys.executable,"-B",*sys.argv[1:]])\n'
                ' with open('+repr(str(calls))+',"a") as stream:stream.write(json.dumps(["retention-query",code])+"\\n")\n'
                ' if code in (0,3) and '+repr(bootstrap in (False,'symlink'))+':\n'
                '  bootstrap=Path('+repr(str(ci/'prepare_pr46_host.py'))+');bootstrap.unlink()\n'
                +('  bootstrap.symlink_to('+repr(str(ci/'apple_ci.sh'))+')\n' if bootstrap=='symlink' else '')+
                ' raise SystemExit(code)\n'
                'if len(sys.argv)>1 and sys.argv[1].endswith("prepare_pr46_host.py"):\n'
                ' with open('+repr(str(calls))+',"a") as stream:stream.write(json.dumps(["pr46-bootstrap"])+"\\n")\n'
                ' raise SystemExit('+str(helper_code)+')\n'
                'os.execv('+repr(sys.executable)+',['+repr(sys.executable)+',"-B",*sys.argv[1:]])\n')
            adapter.chmod(0o700)
            process=subprocess.run(['bash',str(ci/'apple_ci.sh'),'macos'],cwd=root,env=environment,capture_output=True,text=True)
            rows=[json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
            self.assertNotIn('ab'*16,process.stdout+process.stderr)
            return process,rows
    def test_both_sources_absent_preserves_legacy_flow_even_with_installed_script(self):
        process,calls=self.run_case('absent',helper_code=1)
        self.assertEqual(process.returncode,0,process.stdout)
        self.assertNotIn(['pr46-bootstrap'],calls)
        self.assertTrue(any(c[0]=='test' for c in calls))
        self.assertIn('cli-replay-without-python-path',process.stdout)
    def test_complete_feature_requires_helper_before_full_tests(self):
        process,calls=self.run_case('complete')
        self.assertEqual(process.returncode,0,process.stdout)
        self.assertLess(calls.index(['pr46-bootstrap']),next(i for i,c in enumerate(calls) if c[0]=='test'))
    def test_failed_helper_blocks_every_full_test(self):
        process,calls=self.run_case('complete',helper_code=1)
        self.assertEqual(process.returncode,78)
        self.assertIn(['pr46-bootstrap'],calls)
        self.assertFalse(any(c[0]=='test' for c in calls))
        self.assertIn('PR46_HOST_PREREQUISITE_FAILED',process.stdout)
    def test_partial_symlink_dangling_and_missing_bootstrap_fail_closed(self):
        for kind,script in [('partial',True),('partial-host',True),('symlink',True),('dangling',True),('complete',False),('complete','symlink')]:
            with self.subTest(kind=kind,script=script):
                process,calls=self.run_case(kind,bootstrap=script)
                self.assertEqual(process.returncode,78,process.stdout)
                self.assertFalse(any(c[0]=='test' for c in calls))
                self.assertNotIn(['pr46-bootstrap'],calls)

if __name__=='__main__':unittest.main()
