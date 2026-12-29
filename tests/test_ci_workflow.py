"""Structured workflow and shell orchestration tests; mocks are not Apple evidence."""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]


class WorkflowTests(unittest.TestCase):
    def test_jobs_are_independent_and_no_missing_package_skip_or_secrets(self):
        workflow=json.loads((ROOT/'.github/workflows/koe-p1.yml').read_text())
        jobs=workflow['jobs']
        self.assertEqual(set(jobs),{'changes','final-status','python-contracts','swift-macos','swift-ios','command-safety','credential-safety'})
        self.assertEqual(workflow['permissions'],{'contents':'read'})
        self.assertNotIn('if',jobs['changes'])
        self.assertIn('always()',jobs['final-status']['if'])
        for name,lane in (('python-contracts','python'),('swift-macos','macos'),('swift-ios','ios'),('command-safety','command'),('credential-safety','credentials')):
            self.assertEqual(jobs[name]['if'],"needs.changes.outputs."+lane+" == 'true'")
            self.assertIn('changes',jobs[name]['needs'])
        for job in jobs.values():
            for step in job['steps']:
                self.assertNotIn('continue-on-error',step)
                self.assertNotIn('if',step)
                self.assertTrue('secrets.' not in json.dumps(step),'workflow must not reference secret inputs')
        self.assertTrue(any(shlex.split(s.get('run',''))[:2]==['python','tools/ci/run_command_safety.py'] for s in jobs['command-safety']['steps']))
        self.assertTrue(any(s.get('run')=='python tools/ci/check_contracts.py' for s in jobs['python-contracts']['steps']))
        self.assertTrue(any(s.get('run')=='bash tools/ci/apple_ci.sh ios' for s in jobs['swift-ios']['steps']))
        self.assertTrue(any(s.get('run')=='python -m unittest discover -s tests -p test_ci_swift_reports.py -v' for s in jobs['swift-macos']['steps']))
        self.assertTrue(any(s.get('with',{}).get('python-version')=='3.12' for s in jobs['swift-macos']['steps']))
        for name in ('command-safety','credential-safety'):
            self.assertIn('KOE_DEVELOPER_DIR',jobs[name]['env'])


class AppleScriptOrchestrationTests(unittest.TestCase):
    def fixture(self,root,*,os_version='26.2',ios='26.2',packages=True,swift_test_failure=False,replay_failure=False,noisy_replay=False):
        tools=root/'bin';tools.mkdir()
        scratch=root/'tmp';scratch.mkdir()
        binary=root/'cli-bin';binary.mkdir()
        log=root/'calls.jsonl'
        def executable(name,source):
            path=tools/name;path.write_text(source);path.chmod(0o700)
        executable('uname','#!/bin/bash\nprintf "Darwin\\n"\n')
        executable('sw_vers','#!/bin/bash\nprintf "'+os_version+'\\n"\n')
        executable('xcodebuild','#!/bin/bash\nprintf "Xcode 26.2\\nBuild version synthetic\\n"\n')
        executable('git','#!/bin/bash\nprintf "'+'f'*40+'\\n"\n')
        executable('xcrun','#!/bin/bash\nif [[ $* == *show-sdk-version* ]]; then\n if [[ $* == *iphonesimulator* ]]; then printf "'+ios+'\\n"; else printf "26.2\\n"; fi\nelse printf "'+str(root/'Synthetic.sdk')+'\\n"; fi\n')
        executable('swift','#!'+sys.executable+'\nimport json,os,sys\nfrom pathlib import Path\n'
            'if sys.argv[1:]==["--version"]: print("Apple Swift version 6.2.0"); raise SystemExit(0)\n'
            'assert "GETSEED_AUTH_KEY" not in os.environ\n'
            'with open('+repr(str(log))+',"a") as stream: stream.write(json.dumps(sys.argv[1:])+"\\n")\n'
            'if "--show-bin-path" in sys.argv: print('+repr(str(binary))+')\n'
            +('if sys.argv[1]=="test": print("synthetic-private-test-payload",file=sys.stderr); raise SystemExit(1)\n' if swift_test_failure else ''))
        contract=root/'contracts/p0/v1/receive.json';contract.parent.mkdir(parents=True)
        contract.write_bytes((ROOT/'contracts/p0/v1/receive.json').read_bytes())
        cases=json.loads(contract.read_text())['lists'];lines=[]
        for case in cases:
            expected='accept' if case['accept'] else 'reject'
            failed=replay_failure and case['id']=='timeout'
            observed='accept' if failed else expected
            detail='entries='+str(case['count']) if case['accept'] else 'reason=invalidList'
            if failed:detail='entries=0'
            lines.append(f'{"FAIL" if failed else "PASS"} {case["id"]} expected={expected} observed={observed} {detail}')
        lines.append('Lists: '+str(8 if replay_failure else 9)+'/9 matched. Download/Ogg vectors: 44 deferred to ticket 04.')
        if noisy_replay:lines.extend(['synthetic-private-replay-payload /private/not-public', 'FAIL foreign-id expected=accept observed=reject reason=invalidList'])
        source='#!/bin/bash\n[[ -z ${GETSEED_AUTH_KEY+x} ]] || exit 3\n'
        source+='\n'.join("printf '%s\\n' "+shlex.quote(line) for line in lines)+'\n'
        source+='exit '+str(1 if replay_failure else 0)+'\n'
        (binary/'KoeCLI').write_text(source)
        (binary/'KoeCLI').chmod(0o700)
        if packages:
            for package in ('KoeKit','KoeCLI'):
                path=root/'apps/apple'/package;path.mkdir(parents=True);(path/'Package.swift').write_text('// fixture only, never compiled')
        environment=dict(PATH=str(tools)+':/usr/bin:/bin',TMPDIR=str(scratch),GETSEED_AUTH_KEY='ab'*16)
        return environment,log

    def run_script(self,root,mode,**kwargs):
        env,log=self.fixture(root,**kwargs)
        result=subprocess.run(['bash',str(ROOT/'tools/ci/apple_ci.sh'),mode],cwd=root,env=env,capture_output=True,text=True)
        calls=[json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        self.assertTrue('ab'*16 not in result.stdout+result.stderr,'credential marker reached logs')
        return result,calls

    def test_macos_build_test_and_exact_cli_replay_commands(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_script(Path(temp),'macos')
            self.assertEqual(result.returncode,0,result.stdout)
            self.assertTrue(any(c[0]=='test' for c in calls))
            self.assertIn('cli-replay-without-python-path',result.stdout)

    def test_swift_test_failure_still_reports_contract_case_ids_without_raw_logs(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_script(Path(temp),'macos',swift_test_failure=True)
            self.assertEqual(result.returncode,1)
            self.assertIn('PASS timeout expected=reject observed=reject reason=invalidList',result.stdout)
            self.assertTrue('synthetic-private-test-payload' not in result.stdout+result.stderr,'raw Swift failure leaked')
            self.assertIn('cli-replay-without-python-path',result.stdout)

    def test_failed_replay_reports_only_known_id_and_preserves_other_checks(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_script(Path(temp),'macos',replay_failure=True,noisy_replay=True)
            self.assertEqual(result.returncode,1)
            self.assertIn('FAIL timeout expected=reject observed=accept entries=0',result.stdout)
            for value in ('foreign-id','synthetic-private-replay-payload','/private/not-public'):
                self.assertTrue(value not in result.stdout+result.stderr,'unapproved replay output leaked')
            self.assertTrue(any(c[0]=='test' for c in calls))

    def test_ios_only_builds_shared_package_and_never_runs_tests_or_cli(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_script(Path(temp),'ios')
            self.assertEqual(result.returncode,0,result.stdout)
            self.assertEqual(len(calls),1)
            self.assertEqual(calls[0][:3],['build','--package-path','apps/apple/KoeKit'])
            self.assertIn('arm64-apple-ios26.0-simulator',calls[0])
            self.assertNotIn('KoeCLI',calls[0])

    def test_inexact_platform_sdk_or_missing_sources_is_blocked_not_skipped(self):
        for mode,kwargs,reason in [('macos',dict(os_version='27.0.1'),'EXACT_MACOS_26_REQUIRED'),
                                   ('ios',dict(ios='27.3'),'EXACT_IOS_26_SIMULATOR_SDK_REQUIRED'),
                                   ('macos',dict(packages=False),'KOEKIT_NOT_INTEGRATED')]:
            with tempfile.TemporaryDirectory() as temp:
                result,calls=self.run_script(Path(temp),mode,**kwargs)
                self.assertEqual(result.returncode,78)
                self.assertIn(reason,result.stdout)
                self.assertEqual(calls,[])


if __name__=='__main__':unittest.main()
