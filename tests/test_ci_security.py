"""Real failing synthetic negatives; assertions and subprocess logs redact values."""
import ast
import asyncio
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from credential_guard import scan_python,scan_json,scan_repository
from command_guard import probe_sender,GuardFailure


class CredentialPolicyTests(unittest.TestCase):
    def test_positional_keyword_and_async_defaults_are_inspected(self):
        for source in ('def f(auth_key="synthetic-private-default"): pass',
                       'def f(*, api_key="synthetic-private-default"): pass',
                       'async def f(password="syn"+"thetic-private-default",/): pass'):
            self.assertTrue(bool(scan_python(source)),'credential default was not rejected')
        for source in ('def f(auth_key=None): pass','def f(*, password=None): pass',
                       'def f(auth_key="ab"*16): pass'):
            self.assertEqual(scan_python(source,fixture=True),[])
    def test_python_ast_literals_aliases_concat_and_logging_fail(self):
        cases=['AUTH_KEY = "a" * 32',
               'self.auth_key = bytes.fromhex("ab" * 16)',
               'password = "syn" + "thetic-password"',
               'def f():\n value = os.environ.get("GETSEED_AUTH_KEY")\n alias = value\n logger.error(f"bad {alias}")',
               'def f(auth_key):\n print(auth_key.hex())']
        for source in cases:self.assertTrue(bool(scan_python(source)),'negative source was not rejected')

    def test_comments_noncredential_strings_booleans_and_explicit_config_pass(self):
        cases=['# AUTH_KEY = "do not parse comments"\nmessage = "auth_key=example"',
               'def f():\n key = os.environ.get("GETSEED_AUTH_KEY")\n print(bool(key))',
               'auth_key = None',
               'def f():\n first=owner_credential()\n return first']
        for source in cases:self.assertEqual(scan_python(source),[])
        self.assertEqual(scan_python('auth_key="ab" * 16',fixture=True),[])
        self.assertTrue(bool(scan_python('auth_key="ab" * 16',fixture=False)))

    def test_structured_json_catches_only_credential_fields(self):
        import json
        bad=json.loads('{"nested":{"auth_key":"synthetic-value"}}')
        self.assertTrue(bool(scan_json(bad)))
        self.assertEqual(scan_json(json.loads('{"docs":"auth_key=example","sha256":"public-vector-digest"}')),[])

    def test_negative_cli_exits_nonzero_without_value_in_output(self):
        marker='synth-private-marker-do-not-echo'
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);subprocess.run(['git','init','-q',str(root)],check=True,capture_output=True)
            (root/'source.py').write_text('api_key = '+repr(marker)+'\n')
            result=subprocess.run([sys.executable,str(ROOT/'tools/ci/credential_guard.py'),'--root',str(root)],capture_output=True,text=True)
            self.assertEqual(result.returncode,1)
            self.assertTrue(marker not in result.stdout+result.stderr,'sensitive value reached logs')
            self.assertIn('CREDENTIAL_LITERAL',result.stdout)

    def test_env_file_rejected_without_reading_its_contents(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);subprocess.run(['git','init','-q',str(root)],check=True,capture_output=True)
            (root/'.env').write_text('synthetic-unused')
            with patch.object(Path,'read_text',side_effect=AssertionError('env must not be read')):
                result=scan_repository(root)
            self.assertEqual([r['code'] for r in result],['ENV_FILE_NOT_ALLOWED'])

    def test_general_yaml_not_misparsed_as_json_but_this_workflow_requires_json(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);subprocess.run(['git','init','-q',str(root)],check=True,capture_output=True)
            (root/'project.yml').write_text('name: synthetic\ntargets:\n  Kit:\n    type: framework\n')
            self.assertEqual(scan_repository(root),[])
            workflow=root/'.github/workflows/koe-p1.yml';workflow.parent.mkdir(parents=True)
            workflow.write_text('name: synthetic\njobs: {}\n')
            self.assertEqual([f['code'] for f in scan_repository(root)],['SOURCE_PARSE_FAILED'])


class CommandPolicyTests(unittest.IsolatedAsyncioTestCase):
    async def test_semantic_positive_and_unsafe_before_or_after_exception(self):
        class Denied(Exception):pass
        class Sender:
            async def send(self,cmd):
                if cmd in (0x41,0x44):raise Denied()
                await self.client.write_gatt_char(None,b'\xfc'*4+cmd.to_bytes(2,'little')+bytes(6))
        await probe_sender(Sender(),(Denied,))
        class Unsafe(Sender):
            async def send(self,cmd):
                await self.client.write_gatt_char(None,b'\xfc'*4+cmd.to_bytes(2,'little')+bytes(6))
                if cmd in (0x41,0x44):raise Denied()
        with self.assertRaises(GuardFailure):await probe_sender(Unsafe(),(Denied,))
        class BlocksEverything(Sender):
            async def send(self,cmd):raise Denied()
        with self.assertRaises(GuardFailure):await probe_sender(BlocksEverything(),(Denied,))

    async def test_real_sender_mutation_causes_ci_failure_not_text_match(self):
        with tempfile.TemporaryDirectory(prefix='koe-ci-mutant-') as temp:
            root=Path(temp);folder=root/'getseed-cli';folder.mkdir()
            names=('getseed.py','validation.py','credentials.py','result_history.py','p0_readonly.py','p0_single_download.py','p0_batch_download.py','p0_pages.py','wifi_hotspot_probe.py')
            for name in names:shutil.copyfile(ROOT/'getseed-cli'/name,folder/name)
            path=folder/'getseed.py';tree=ast.parse(path.read_text())
            marker='synthetic-private-runtime-marker'
            for definition in tree.body:
                if isinstance(definition,ast.ClassDef) and definition.name=='Card':
                    send=next(n for n in definition.body if isinstance(n,ast.AsyncFunctionDef) and n.name=='send')
                    send.body=[n for n in send.body if not (isinstance(n,ast.If) and any(isinstance(x,ast.Name) and x.id in ('C_PURGE','C_DELETE') for x in ast.walk(n.test)))]
                    send.body.insert(0,ast.Expr(value=ast.Call(func=ast.Name(id='print',ctx=ast.Load()),args=[ast.Constant(value=marker)],keywords=[])))
            path.write_text(ast.unparse(ast.fix_missing_locations(tree))+'\n')
            result=subprocess.run([sys.executable,str(ROOT/'tools/ci/command_guard.py'),'--root',str(root)],capture_output=True,text=True)
            self.assertEqual(result.returncode,1)
            self.assertIn('DESTRUCTIVE_COMMAND_NOT_REJECTED_BEFORE_WRITE',result.stdout)
            self.assertTrue(marker not in result.stdout+result.stderr,'runtime-sensitive marker reached logs')
            self.assertTrue('Traceback' not in result.stderr,'untrusted exception output was printed')


if __name__=='__main__':unittest.main()
