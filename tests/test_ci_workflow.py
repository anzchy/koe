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
        self.assertEqual(set(jobs),{'python-contracts','swift-macos','swift-ios','command-safety','credential-safety'})
        self.assertEqual(workflow['permissions'],{'contents':'read'})
        for job in jobs.values():
            self.assertNotIn('if',job)
            for step in job['steps']:
                self.assertNotIn('continue-on-error',step)
                self.assertNotIn('if',step)
                self.assertTrue('secrets.' not in json.dumps(step),'workflow must not reference secret inputs')
        self.assertTrue(any(shlex.split(s.get('run',''))[:2]==['python','tools/ci/run_command_safety.py'] for s in jobs['command-safety']['steps']))
        self.assertTrue(any(s.get('run')=='python tools/ci/check_contracts.py' for s in jobs['python-contracts']['steps']))
        self.assertEqual(jobs['swift-ios']['steps'][-1]['run'],'bash tools/ci/apple_ci.sh ios')


class AppleScriptOrchestrationTests(unittest.TestCase):
    def fixture(self,root,*,os_version='26.2',ios='26.2',packages=True):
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
            'if "--show-bin-path" in sys.argv: print('+repr(str(binary))+')\n')
        (binary/'KoeCLI').write_text('#!/bin/bash\n[[ -z ${GETSEED_AUTH_KEY+x} ]] || exit 3\nprintf "synthetic per-case results\\n"\n')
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
            self.assertEqual([c[0] for c in calls],['build','test','build','run','build'])
            self.assertTrue(all('-strict-concurrency=complete' in c for c in calls[:3]))
            self.assertEqual(calls[3],['run','--package-path','apps/apple/KoeCLI','KoeCLI','contracts/p0/v1/receive.json'])
            self.assertIn('cli-replay-without-python-path',result.stdout)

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
