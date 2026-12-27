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


if __name__=='__main__':unittest.main()

# Shared MOCK producer for cross-version gate tests. It writes structured case
# identities only when the consumer genuinely requests xunit output. It never
# invokes Swift or substitutes a real Store helper.
def synthetic_domain_report(argv,*,layout='combined',domains=('KoeStoreTests','KoeKitTests'),disposition='passed',unselected_zero=False):
    import xml.etree.ElementTree as ET
    package=argv[argv.index('--package-path')+1] if '--package-path' in argv else ''
    selector=argv[argv.index('--filter')+1] if '--filter' in argv else ''
    requested=[d for d in ('KoeStoreTests','KoeKitTests','KoeCLITests') if d in selector]
    if not requested:requested=['KoeCLITests'] if package.endswith('KoeCLI') else ['KoeStoreTests','KoeKitTests']
    available=[d for d in requested if d in domains or d=='KoeCLITests']
    if '--xunit-output' in argv and disposition!='unfinished':
        target=Path(argv[argv.index('--xunit-output')+1]);target.parent.mkdir(parents=True,exist_ok=True)
        root=ET.Element('testsuites')
        for domain in available:
            suite=ET.SubElement(root,'testsuite',name=domain,tests='1')
            case=ET.SubElement(suite,'testcase',classname=domain+'.SyntheticRequiredSuite',name='syntheticReached')
            if domain=='KoeStoreTests' and disposition=='disabled':ET.SubElement(case,'skipped')
            if domain=='KoeStoreTests' and disposition=='failed':ET.SubElement(case,'failure',message='synthetic failure')
        ET.ElementTree(root).write(target,encoding='unicode')
    lines=[]
    if layout=='combined' or selector or package.endswith('KoeCLI'):
        lines=['◇ Test run started.']
        for domain in available:lines.append('✔ Suite '+domain+'.SyntheticRequiredSuite passed after 0.001 seconds.')
        if disposition=='disabled' and 'KoeStoreTests' in requested:lines.append('➜ Test synthetic() skipped: synthetic only')
        if disposition=='unfinished' and 'KoeStoreTests' in requested:return '\n'.join(lines)
        count=3 if package.endswith('KoeCLI') else (18 if 'KoeStoreTests' in selector else (215 if 'KoeKitTests' in selector else 233))
        if selector and not available:count=0
        state='failed' if disposition=='failed' and 'KoeStoreTests' in requested else 'passed'
        lines.append(f'✔ Test run with {count} tests in 2 suites {state} after 0.001 seconds.')
        if unselected_zero and selector:lines.extend(['◇ Test run started.','✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.'])
    else:
        for domain,count in [('KoeStoreTests',18),('KoeKitTests',215)]:
            lines.append('◇ Test run started.')
            if domain in available:lines.append('✔ Suite '+domain+'.SyntheticRequiredSuite passed after 0.001 seconds.')
            if domain=='KoeStoreTests' and disposition=='disabled':lines.append('➜ Test synthetic() skipped: synthetic only')
            if domain=='KoeStoreTests' and disposition=='unfinished':continue
            state='failed' if domain=='KoeStoreTests' and disposition=='failed' else 'passed'
            lines.append(f'✔ Test run with {count} tests in 2 suites {state} after 0.001 seconds.')
    return '\n'.join(lines)
