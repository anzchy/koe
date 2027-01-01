"""Pure read-only pin checks and mock orchestration. No platform/device evidence."""
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from verify_package_locks import verify_lock,verify_production_locks,PackageLockFailure,swift_summary,REVISION


def lock_data(origin='a',version='7.12.1',revision=REVISION):
    return dict(version=3,originHash=origin*64,pins=[dict(identity='grdb.swift',kind='remoteSourceControl',
        location='https://github.com/groue/GRDB.swift.git',state=dict(version=version,revision=revision))])

def production(root):
    for name in ('KoeKit','KoeCLI','KoeProbe'):
        path=root/'apps/apple'/name;path.mkdir(parents=True,exist_ok=True)
        (path/'Package.swift').write_text('let fixture = "KoeStore GRDB"')
        (path/'Package.resolved').write_text(json.dumps(lock_data()))


class PackageLockTests(unittest.TestCase):
    def test_separate_real_origin_hashes_are_read_only_and_not_synthesized(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);production(root)
            locks=[root/'apps/apple'/p/'Package.resolved' for p in ('KoeKit','KoeCLI','KoeProbe')]
            for path,char in zip(locks,'abc'):path.write_text(json.dumps(lock_data(char)))
            before=[p.read_bytes() for p in locks]
            self.assertTrue(verify_production_locks(root))
            self.assertEqual(before,[p.read_bytes() for p in locks])
            project=root/'Package.resolved';project.write_text(json.dumps(lock_data('d')))
            self.assertTrue(verify_lock(project))
            self.assertEqual(json.loads(project.read_text())['originHash'],'d'*64)

    def test_missing_version_revision_provider_extra_and_branch_pins_fail(self):
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'Package.resolved'
            with self.assertRaisesRegex(PackageLockFailure,'PACKAGE_LOCK_MISSING'):verify_lock(path)
            values=[lock_data(version='7.12.2'),lock_data(revision='f'*40)]
            bad=lock_data();bad['pins'][0]['location']='https://synthetic.invalid/provider';values.append(bad)
            bad=lock_data();bad['pins'].append(bad['pins'][0]);values.append(bad)
            bad=lock_data();bad['pins'][0]['state']['branch']='synthetic';values.append(bad)
            for value in values:
                path.write_text(json.dumps(value))
                with self.assertRaisesRegex(PackageLockFailure,'PACKAGE_LOCK_PIN_MISMATCH'):verify_lock(path)

    def test_symlink_malformed_duplicate_and_private_payload_are_redacted(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);path=root/'Package.resolved';target=root/'synthetic-private-value'
            target.write_text('synthetic-private-value')
            path.symlink_to(target)
            with self.assertRaisesRegex(PackageLockFailure,'PACKAGE_LOCK_UNSAFE'):verify_lock(path)
            path.unlink()
            for text in ('synthetic-private-value','{"version":3,"version":2,"pins":[]}',json.dumps(dict(version=3,pins=[],originHash='synthetic-private-value'))):
                path.write_text(text)
                try:verify_lock(path)
                except PackageLockFailure as error:
                    self.assertNotIn('synthetic-private-value',str(error));self.assertNotIn(temp,str(error))
                else:self.fail('invalid lock accepted')

    def test_v2_project_lock_is_valid_without_copying_origin_hash(self):
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'Package.resolved';data=lock_data();data['version']=2;data.pop('originHash')
            path.write_text(json.dumps(data));self.assertTrue(verify_lock(path))

    def test_cli_missing_pin_is_nonzero_and_emits_only_a_fixed_reason(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);production(root);(root/'apps/apple/KoeCLI/Package.resolved').unlink()
            result=subprocess.run([sys.executable,'-B',str(ROOT/'tools/ci/verify_package_locks.py'),'--repo',str(root)],capture_output=True,text=True)
            self.assertEqual(result.returncode,1)
            self.assertEqual(json.loads(result.stdout)['reason'],'PACKAGE_LOCK_MISSING')
            self.assertNotIn(temp,result.stdout+result.stderr)

    def test_expected_products_must_all_finish_nonzero_and_unskipped(self):
        report='◇ Test run started.\n✔ Test run with 18 tests in 2 suites passed\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed'
        self.assertTrue(swift_summary(report,2)['passed'])
        self.assertEqual(swift_summary(report,2)['executed'],233)
        self.assertFalse(swift_summary(report.split('◇ Test run started.')[2],2)['passed'])
        self.assertFalse(swift_summary(report.replace('18 tests','0 tests'),2)['passed'])
        self.assertFalse(swift_summary(report.replace('2 suites passed','2 suites failed'),2)['passed'])
        self.assertFalse(swift_summary(report+'\n◇ Test run started.',2)['passed'])
        disabled=report.replace('✔ Test run with 18','➜ Test synthetic() skipped: synthetic\n✔ Test run with 18')
        self.assertFalse(swift_summary(disabled,2)['passed'])


class AppleC1MockOrchestrationTests(unittest.TestCase):
    def run_fixture(self,root,mode,*,report=None,drift=False,missing=False,ios='26.2',domain_layout=None,domain_ids=('KoeStoreTests','KoeKitTests'),domain_disposition='passed',app_domain=None):
        # Reuse the existing explicitly mocked tool fixture. These executables
        # never run a Store Swift test and are never offered as helper evidence.
        from test_ci_workflow import AppleScriptOrchestrationTests
        env,log=AppleScriptOrchestrationTests().fixture(root,ios=ios)
        (root/'bin/python3').symlink_to(sys.executable)
        production(root)
        if missing:(root/'apps/apple/KoeProbe/Package.resolved').unlink()
        tool=root/'bin/swift'
        with tool.open('a') as stream:
            if drift:
                stream.write('if sys.argv[1]=="package":\n p=Path('+repr(str(root/'apps/apple/KoeKit/Package.resolved'))+'); d=json.loads(p.read_text());d["pins"][0]["state"]["version"]="7.12.2";p.write_text(json.dumps(d))\n')
            if app_domain:
                stream.write('if sys.argv[1]=="test" and "apps/apple/KoeApp" in sys.argv:\n Path(sys.argv[sys.argv.index("--xunit-output")+1]).write_text(\'<testsuite tests="1"><testcase classname="'+app_domain+'.One" name="one"/></testsuite>\'); print("✔ Test run with 1 test in 1 suite passed"); raise SystemExit(0)\n')
            output=report or '◇ Test run started.\n✔ Test run with 18 tests in 2 suites passed\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed'
            if domain_layout is not None:
                stream.write('if sys.argv[1]=="test":\n sys.dont_write_bytecode=True; sys.path.insert(0,'+repr(str(ROOT/'tests'))+'); from test_ci_environment import synthetic_domain_report; print(synthetic_domain_report(sys.argv[1:],layout='+repr(domain_layout)+',domains='+repr(domain_ids)+',disposition='+repr(domain_disposition)+'))\n')
            else:
                stream.write('if sys.argv[1]=="test":\n sys.dont_write_bytecode=True; sys.path.insert(0,'+repr(str(ROOT/'tests'))+'); from test_ci_environment import synthetic_domain_report; generated=synthetic_domain_report(sys.argv[1:],layout="split"); print('+repr(output)+' if "KoeCLI" not in sys.argv[sys.argv.index("--package-path")+1] else generated)\n')
        result=subprocess.run(['bash',str(ROOT/'tools/ci/apple_ci.sh'),mode],cwd=root,env=env,capture_output=True,text=True)
        calls=[json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return result,calls

    def test_c1_domains_accept_actual_combined_and_split_formats_with_selected_identity_proof(self):
        for layout in ('combined','split'):
            with self.subTest(layout=layout),tempfile.TemporaryDirectory() as temp:
                result,calls=self.run_fixture(Path(temp),'macos',domain_layout=layout)
                self.assertEqual(result.returncode,0)
                full=[a for a in calls if a[0]=='test' and a[a.index('--package-path')+1].endswith('KoeKit')]
                self.assertTrue(full,'full package execution absent')
                self.assertTrue(all('--filter' not in a and '--xunit-output' in a for a in full),'full structured identity proof absent')
                self.assertIn('"KoeStoreTests": 18',result.stdout)
                self.assertIn('"KoeKitTests": 215',result.stdout)

    def test_c1_missing_required_domain_rejects_despite_passing_aggregate_counts(self):
        for available in (('KoeKitTests',),('KoeStoreTests',)):
            with self.subTest(available=available),tempfile.TemporaryDirectory() as temp:
                result,_=self.run_fixture(Path(temp),'macos',domain_layout='split',domain_ids=available)
                self.assertNotEqual(result.returncode,0)

    def test_apple_ci_runs_actual_cli_tests_not_only_replay_or_build(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'macos')
            self.assertEqual(result.returncode,0)
            self.assertTrue(any(a[0]=='test' and '--package-path' in a and a[a.index('--package-path')+1].endswith('KoeCLI') for a in calls),'CLI test domain never run')

    def test_koe_app_tests_run_with_their_own_domain_when_the_app_exists(self):
        for manifest,domain,code in ((True,'KoeAppTests',0),(True,'OtherTests',1),(False,'KoeAppTests',78)):
            with self.subTest(manifest=manifest,domain=domain),tempfile.TemporaryDirectory() as temp:
                root=Path(temp);app=root/'apps/apple/KoeApp';app.mkdir(parents=True)
                if manifest:(app/'Package.swift').write_text('// synthetic')
                result,calls=self.run_fixture(root,'macos',app_domain=domain)
                self.assertEqual(result.returncode,code,result.stdout)
                tests=[c for c in calls if c[0]=='test' and 'apps/apple/KoeApp' in c]
                self.assertEqual(len(tests),1 if manifest else 0)
                if manifest:self.assertIn('-strict-concurrency=complete',tests[0])

    def test_real_preparation_is_ordered_before_default_helper_and_tests(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'macos')
            self.assertEqual(result.returncode,0,result.stdout)
            resolves=[c for c in calls if c[0]=='package']
            self.assertEqual([c[c.index('--package-path')+1] for c in resolves],['apps/apple/KoeKit','apps/apple/KoeCLI','apps/apple/KoeProbe'])
            build=next(i for i,c in enumerate(calls) if c[0]=='build' and c[c.index('--package-path')+1]=='apps/apple/KoeCLI')
            tests=next(i for i,c in enumerate(calls) if c[0]=='test')
            self.assertLess(max(calls.index(c) for c in resolves),build);self.assertLess(build,tests)
            self.assertNotIn('--scratch-path',calls[build])
            self.assertIn('--disable-automatic-resolution',calls[build])
            self.assertIn('"executed": 233',result.stdout)
            for flag in ('--cache-path','--config-path','--security-path'):
                self.assertEqual(resolves[0][resolves[0].index(flag)+1],calls[build][calls[build].index(flag)+1])

    def test_missing_and_post_resolution_drift_are_nonzero_before_tests(self):
        for mode in ('missing','drift'):
            with self.subTest(mode=mode),tempfile.TemporaryDirectory() as temp:
                result,calls=self.run_fixture(Path(temp),'macos',**{mode:True})
                self.assertNotEqual(result.returncode,0)
                self.assertFalse(any(c[0]=='test' for c in calls))
                self.assertIn('PACKAGE_LOCK_',result.stdout)

    def test_zero_or_disabled_store_product_is_literal_ci_failure(self):
        reports=['◇ Test run started.\n✔ Test run with 0 tests in 0 suites passed\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed',
                 '◇ Test run started.\n➜ Test synthetic() skipped: synthetic\n✔ Test run with 18 tests in 2 suites passed\n◇ Test run started.\n✔ Test run with 215 tests in 64 suites passed']
        for report in reports:
            with tempfile.TemporaryDirectory() as temp:
                result,_=self.run_fixture(Path(temp),'macos',report=report)
                self.assertEqual(result.returncode,1)
                self.assertIn('shared-macos-test-products',result.stdout)

    def test_ios_store_resolves_in_its_actual_scratch_and_builds_explicit_product(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'ios')
            self.assertEqual(result.returncode,0,result.stdout)
            builds=[c for c in calls if c[0]=='build']
            self.assertEqual(len(builds),2)
            self.assertNotIn('--product',builds[0]) # preserve the original full shared package compile
            build=next(c for c in builds if '--product' in c)
            resolution=next(c for c in calls if c[0]=='package' and c[c.index('--package-path')+1]=='apps/apple/KoeKit')
            self.assertEqual(build[build.index('--scratch-path')+1],resolution[resolution.index('--scratch-path')+1])
            self.assertEqual(build[build.index('--product')+1],'KoeStore')
            self.assertIn('arm64-apple-ios26.0-simulator',build)
            self.assertIn('--disable-automatic-resolution',build)
            self.assertFalse(any(c[0]=='test' for c in calls))

    def test_wrong_ios_sdk_blocks_before_dependency_requests(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'ios',ios='27.3')
            self.assertEqual(result.returncode,78)
            self.assertEqual(calls,[])

if __name__=='__main__':unittest.main()
