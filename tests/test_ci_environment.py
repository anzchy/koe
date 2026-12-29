"""Manual Xcode selection reaches Python-launched tools as literal environment."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from apple_environment import tool_environment,EnvironmentFailure
from run_command_safety import run_safety
from verify_safety_report import ReportFailure
from swift_credential_guard import build_guard


class ToolEnvironmentTests(unittest.TestCase):
    def test_manual_selection_overrides_default_sdk_and_excludes_other_variables(self):
        with tempfile.TemporaryDirectory() as temp:
            developer=Path(temp)/'Xcode $(literal).app/Contents/Developer';developer.mkdir(parents=True)
            with patch.dict(os.environ,dict(PATH='/usr/bin:/bin',DEVELOPER_DIR='/default-xcode',SDKROOT='/old-sdk',
                    KOE_DEVELOPER_DIR=str(developer),GETSEED_AUTH_KEY='ab'*16),clear=True):
                env=tool_environment()
            self.assertTrue(env.get('DEVELOPER_DIR')==str(developer),'manual developer selection lost')
            self.assertNotIn('SDKROOT',env)
            self.assertNotIn('KOE_DEVELOPER_DIR',env)
            self.assertNotIn('GETSEED_AUTH_KEY',env)

    def test_invalid_injection_is_rejected_without_exposing_input(self):
        for value in ('relative/Developer','/missing-xcode','/tmp/Xcode\nINJECTED=private-marker'):
            with patch.dict(os.environ,{'KOE_DEVELOPER_DIR':value},clear=True):
                with self.assertRaises(EnvironmentFailure) as caught:tool_environment()
                self.assertEqual(str(caught.exception),'INVALID_DEVELOPER_DIRECTORY')

    def test_filtered_swift_test_resolves_selected_tool_before_execution(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);developer=root/'Developer';developer.mkdir()
            package=root/'Package';package.mkdir();(package/'Package.swift').write_text('// synthetic fixture')
            selected=root/'selected-swift'
            calls=[]
            def lookup(command,**kwargs):
                self.assertEqual(command,['xcrun','--find','swift'])
                self.assertTrue(kwargs['env'].get('DEVELOPER_DIR')==str(developer),'wrong selected developer')
                self.assertNotIn('SDKROOT',kwargs['env'])
                return str(selected)+'\n'
            def execute(command,**kwargs):
                calls.append(command)
                self.assertTrue(command[0]==str(selected),'wrong Swift executable')
                self.assertTrue(kwargs['env'].get('DEVELOPER_DIR')==str(developer),'selection not passed to child')
                self.assertNotIn('shell',kwargs)
                report=Path(command[command.index('--xunit-output')+1])
                report.write_text('<testsuite><testcase classname="CommandSafety" name="denyDelete"/></testsuite>')
                return subprocess.CompletedProcess(command,0)
            with patch.dict(os.environ,dict(PATH='/usr/bin:/bin',KOE_DEVELOPER_DIR=str(developer),SDKROOT='/old-sdk'),clear=True),patch('run_command_safety.subprocess.check_output',side_effect=lookup),patch('run_command_safety.subprocess.run',side_effect=execute):
                self.assertEqual(run_safety(package),1)
            self.assertEqual(len(calls),1)

    def test_swift_parser_selection_applies_to_discovery_sdk_and_compiler(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);developer=root/'Developer';developer.mkdir()
            compiler=developer/'Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc'
            def lookup(command,**kwargs):
                self.assertTrue(kwargs['env'].get('DEVELOPER_DIR')==str(developer),'manual selection not used')
                if command==['xcrun','--find','swiftc']:return str(compiler)+'\n'
                self.assertEqual(command,['xcrun','--sdk','macosx','--show-sdk-path'])
                return str(root/'Selected.sdk')+'\n'
            def compile(command,**kwargs):
                self.assertTrue(command[0]==str(compiler),'wrong Swift parser compiler')
                self.assertTrue(kwargs['env'].get('DEVELOPER_DIR')==str(developer),'wrong compiler environment')
                self.assertTrue(kwargs['env'].get('SDKROOT')==str(root/'Selected.sdk'),'mixed SDK environment')
                self.assertNotIn('shell',kwargs)
                return subprocess.CompletedProcess(command,0)
            with patch.dict(os.environ,dict(PATH='/usr/bin:/bin',KOE_DEVELOPER_DIR=str(developer)),clear=True),patch('swift_credential_guard.subprocess.check_output',side_effect=lookup),patch('swift_credential_guard.subprocess.run',side_effect=compile):
                self.assertEqual(build_guard(root),root/'swift-credential-guard')




# Shared MOCK producer for cross-version gate tests. It writes structured case
# identities only when the consumer genuinely requests xunit output. It never
# invokes Swift or substitutes a real Store helper.
def synthetic_domain_report(argv,*,layout='combined',domains=('KoeStoreTests','KoeKitTests'),disposition='passed',unselected_zero=False):
    """Synthetic identity receipts match the real test counts, not just log claims.

    The suffixed output models Swift6.4's actual naming. Full-package proof does
    not need selected reruns and therefore never emits an unselected zero run.
    """
    import xml.etree.ElementTree as ET
    package=argv[argv.index('--package-path')+1] if '--package-path' in argv else ''
    selector=argv[argv.index('--filter')+1] if '--filter' in argv else ''
    requested=[d for d in ('KoeStoreTests','KoeKitTests','KoeCLITests') if d in selector]
    if not requested:requested=['KoeCLITests'] if package.endswith('KoeCLI') else ['KoeStoreTests','KoeKitTests']
    available=[d for d in requested if d in domains or d=='KoeCLITests']
    sizes={'KoeStoreTests':18,'KoeKitTests':215,'KoeCLITests':4}
    if '--xunit-output' in argv and disposition!='unfinished':
        target=Path(argv[argv.index('--xunit-output')+1]);target.parent.mkdir(parents=True,exist_ok=True)
        target=target.with_name(target.stem+'-swift-testing.xml')
        root=ET.Element('testsuites')
        for domain in available:
            suite=ET.SubElement(root,'testsuite',name=domain,tests=str(sizes[domain]))
            for i in range(sizes[domain]):
                case=ET.SubElement(suite,'testcase',classname=domain+'.SyntheticRequiredSuite',name='syntheticReached'+str(i))
                if domain=='KoeStoreTests' and disposition=='disabled':ET.SubElement(case,'skipped')
                if domain=='KoeStoreTests' and disposition=='failed':ET.SubElement(case,'failure',message='synthetic failure')
        ET.ElementTree(root).write(target,encoding='unicode')
    lines=[]
    groups=[requested] if layout=='combined' or selector or package.endswith('KoeCLI') else [[d] for d in requested]
    for group in groups:
        lines.append('◇ Test run started.')
        for domain in group:
            if domain in available:lines.append('✔ Suite '+domain+'.SyntheticRequiredSuite passed after 0.001 seconds.')
        if disposition=='disabled' and 'KoeStoreTests' in group:lines.append('➜ Test synthetic() skipped: synthetic only')
        if disposition=='unfinished' and 'KoeStoreTests' in group:continue
        count=sum(sizes[d] for d in group if d in available)
        state='failed' if disposition=='failed' and 'KoeStoreTests' in group else 'passed'
        lines.append(f'✔ Test run with {count} tests in 2 suites {state} after 0.001 seconds.')
    return '\n'.join(lines)


class RetentionHostHelperOrchestrationTests(unittest.TestCase):
    """MOCK subprocess orchestration only; never Apple/platform evidence."""
    script_path=ROOT/'tools/ci/apple_ci.sh'

    def run_fixture(self,root,mode,*,declared=True,marker=True,fail_build=False):
        import json
        from test_ci_workflow import AppleScriptOrchestrationTests
        from test_ci_package_locks import production
        env,log=AppleScriptOrchestrationTests().fixture(root)
        (root/'bin/python3').symlink_to(sys.executable)
        production(root)
        if declared:
            with (root/'apps/apple/KoeKit/Package.swift').open('a') as stream:
                stream.write('\nlet fixture = .executableTarget(name: "RetentionProcessHarness", dependencies: ["KoeStore"])\n')
        if marker:
            source=root/'apps/apple/KoeKit/Tests/RetentionProcessHarness/main.swift';source.parent.mkdir(parents=True);source.write_text('// synthetic never compiled')
            tests=root/'apps/apple/KoeKit/Tests/KoeStoreTests/RetentionObservationProcessTests.swift';tests.parent.mkdir(parents=True);tests.write_text('// synthetic marker')
        with (root/'bin/swift').open('a') as stream:
            if fail_build:
                stream.write('if sys.argv[1]=="build" and "--product" in sys.argv and sys.argv[sys.argv.index("--product")+1]=="RetentionProcessHarness": print("synthetic-private-host-failure",file=sys.stderr); raise SystemExit(65)\n')
            stream.write('if sys.argv[1]=="test":\n sys.dont_write_bytecode=True; sys.path.insert(0,'+repr(str(ROOT/'tests'))+'); from test_ci_environment import synthetic_domain_report; print(synthetic_domain_report(sys.argv[1:]))\n')
        result=subprocess.run(['bash',str(self.script_path),mode],cwd=root,env=env,capture_output=True,text=True)
        calls=[json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return result,calls

    def test_declared_helper_is_built_before_shared_tests_with_same_locked_flags(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'macos')
            self.assertEqual(result.returncode,0,result.stdout)
            helper=next(i for i,a in enumerate(calls) if a[0]=='build' and '--product' in a and a[a.index('--product')+1]=='RetentionProcessHarness')
            tests=next(i for i,a in enumerate(calls) if a[0]=='test' and a[a.index('--package-path')+1]=='apps/apple/KoeKit')
            self.assertLess(helper,tests)
            self.assertIn('--disable-automatic-resolution',calls[helper]);self.assertIn('-strict-concurrency=complete',calls[helper])
            for flag in ('--cache-path','--config-path','--security-path'):
                self.assertEqual(calls[helper][calls[helper].index(flag)+1],calls[tests][calls[tests].index(flag)+1])
            self.assertIn('PASS: retention-process-helper-build',result.stdout)

    def test_nonzero_host_build_stops_before_any_tests_and_withholds_raw_output(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'macos',fail_build=True)
            self.assertEqual(result.returncode,1)
            self.assertFalse(any(a[0]=='test' for a in calls))
            self.assertIn('FAIL: retention-process-helper-build',result.stdout)
            self.assertNotIn('synthetic-private-host-failure',result.stdout+result.stderr)

    def test_legacy_tree_without_fixture_target_keeps_original_shared_execution(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'macos',declared=False,marker=False)
            self.assertEqual(result.returncode,0,result.stdout)
            self.assertFalse(any('RetentionProcessHarness' in a for a in calls))
            self.assertTrue(any(a[0]=='test' for a in calls))

    def test_orphaned_fixture_sources_are_blocked_before_tests_not_silently_skipped(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'macos',declared=False)
            self.assertEqual(result.returncode,78)
            self.assertFalse(any(a[0]=='test' for a in calls))
            self.assertIn('RETENTION_HELPER_REQUIREMENT_UNAVAILABLE',result.stdout)

    def test_ios_with_host_fixture_compiles_shared_targets_without_helper_or_tests(self):
        with tempfile.TemporaryDirectory() as temp:
            result,calls=self.run_fixture(Path(temp),'ios')
            self.assertEqual(result.returncode,0,result.stdout)
            builds=[a for a in calls if a[0]=='build']
            self.assertEqual([a[a.index('--target')+1] for a in builds],['KoeTestSupport','KoeStore'])
            self.assertTrue(all('arm64-apple-ios26.0-simulator' in a for a in builds))
            self.assertFalse(any('RetentionProcessHarness' in a or a[0]=='test' for a in calls))

if __name__=='__main__':unittest.main()
