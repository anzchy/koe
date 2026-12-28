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
