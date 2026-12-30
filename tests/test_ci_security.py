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


class OwnerApprovedParameterTests(unittest.TestCase):
    def current_source(self):
        path = ROOT / 'getseed-cli/wifi_download_probe.py'
        self.assertTrue(path.is_file() and not path.is_symlink(), 'required current source unavailable')
        source = path.read_text(encoding='utf-8')
        tree = ast.parse(source)
        nodes = [n for n in tree.body if isinstance(n, ast.Assign) and len(n.targets) == 1
                 and isinstance(n.targets[0], ast.Name) and n.targets[0].id == 'PASSWORD']
        self.assertTrue(len(nodes) == 1, 'required current binding unavailable')
        value = nodes[0].value
        self.assertTrue(isinstance(value, ast.Constant) and type(value.value) is str,
                        'required current literal shape unavailable')
        return source, value.value

    def repository_scan(self, source, relative='getseed-cli/wifi_download_probe.py'):
        import credential_guard as guard
        from unittest.mock import patch
        with tempfile.TemporaryDirectory(prefix='owner-parameter-') as temp:
            root = Path(temp)
            path = root / relative
            path.parent.mkdir(parents=True)
            path.touch(mode=0o600)
            read_text = Path.read_text
            def supplied(actual, *args, **kwargs):
                if actual == path:
                    return source
                return read_text(actual, *args, **kwargs)
            with patch.object(guard, 'repository_paths', return_value=[Path(relative)]), \
                    patch.object(Path, 'read_text', supplied):
                return guard.scan_repository(root)

    def test_current_exact_node_is_classified_through_repository_entry(self):
        source, _ = self.current_source()
        findings = self.repository_scan(source)
        self.assertTrue(not findings, 'the exact owner-approved node was not classified')

    def codes(self, source, relative='getseed-cli/wifi_download_probe.py'):
        import credential_guard as guard
        return [r.code for r in guard.scan_python(source, relative_path=relative)]

    def test_exact_literal_allows_quote_whitespace_and_line_changes(self):
        import json
        _, value = self.current_source()
        for source in ('PASSWORD = ' + repr(value), '\n\nPASSWORD=' + json.dumps(value),
                       'PASSWORD = (' + repr(value) + ')\n'):
            self.assertTrue(not self.codes(source), 'format-only binding was not classified')

    def test_other_paths_copy_rename_and_no_context_remain_strict(self):
        _, value = self.current_source()
        source = 'PASSWORD = ' + repr(value)
        paths = (None, 'wifi_download_probe.py', 'getseed-cli/renamed.py',
                 'other/wifi_download_probe.py', './getseed-cli/wifi_download_probe.py',
                 '/getseed-cli/wifi_download_probe.py', 'getseed-cli/../wifi_download_probe.py',
                 'getseed-cli//wifi_download_probe.py', 'getseed-cli\\wifi_download_probe.py')
        for index, path in enumerate(paths):
            with self.subTest(case=index):
                self.assertTrue('CREDENTIAL_LITERAL' in self.codes(source, path), 'path broadened the exception')

    def test_changed_value_bytes_computation_and_alias_are_not_classified(self):
        _, value = self.current_source()
        cases = ('PASSWORD = ' + repr(value + '-changed'),
                 'PASSWORD = ' + repr(value.encode()),
                 'PASSWORD = ' + repr(value[:1]) + ' + ' + repr(value[1:]),
                 'ALIAS = ' + repr(value) + '\nPASSWORD = ALIAS',
                 'PASSWORD: str = ' + repr(value))
        for index, source in enumerate(cases):
            with self.subTest(case=index):
                self.assertTrue('CREDENTIAL_LITERAL' in self.codes(source), 'nonliteral binding was classified')

    def test_other_sensitive_symbols_scopes_defaults_dict_and_keyword_stay_rejected(self):
        _, value = self.current_source()
        literal = repr(value)
        cases = ('API_KEY = ' + literal, 'password = ' + literal, 'PASSWD = ' + literal,
                 'class Example:\n PASSWORD = ' + literal,
                 'def f():\n PASSWORD = ' + literal,
                 'def f(password=' + literal + '): pass',
                 'data = {"password": ' + literal + '}',
                 'connect(password=' + literal + ')',
                 'if True:\n PASSWORD = ' + literal)
        for index, source in enumerate(cases):
            with self.subTest(case=index):
                self.assertTrue('CREDENTIAL_LITERAL' in self.codes(source), 'scope or sensitive symbol broadened')

    def test_duplicate_aug_namedexpr_delete_and_multi_target_disable_classification(self):
        _, value = self.current_source()
        literal = repr(value)
        base = 'PASSWORD = ' + literal + '\n'
        cases = (base + 'PASSWORD = ' + literal, base + 'PASSWORD += "changed"',
                 base + 'alias = (PASSWORD := ' + literal + ')', base + 'del PASSWORD',
                 'PASSWORD = other = ' + literal, base + 'PASSWORD: str = ' + literal)
        for index, source in enumerate(cases):
            with self.subTest(case=index):
                self.assertTrue('CREDENTIAL_LITERAL' in self.codes(source), 'duplicate binding was classified')

    def test_shadowing_import_definition_argument_and_handler_disable_classification(self):
        _, value = self.current_source()
        base = 'PASSWORD = ' + repr(value) + '\n'
        suffixes = ('def PASSWORD(): pass', 'class PASSWORD: pass', 'def f(PASSWORD): pass',
                    'import package as PASSWORD', 'from package import thing as PASSWORD',
                    'from package import *', 'global PASSWORD',
                    'try:\n pass\nexcept Exception as PASSWORD:\n pass',
                    'for PASSWORD in []: pass', 'with context as PASSWORD: pass')
        for index, suffix in enumerate(suffixes):
            with self.subTest(case=index):
                self.assertTrue('CREDENTIAL_LITERAL' in self.codes(base + suffix), 'hidden binding was classified')

    def test_direct_alias_and_stdout_stderr_logging_remain_tainted(self):
        _, value = self.current_source()
        base = 'PASSWORD = ' + repr(value) + '\n'
        suffixes = ('print(PASSWORD)', 'alias = PASSWORD\nlogger.info(alias)',
                    'logger.debug(f"value: {PASSWORD}")', 'sys.stdout.write(PASSWORD)',
                    'sys.stderr.write(PASSWORD)')
        for index, suffix in enumerate(suffixes):
            with self.subTest(case=index):
                codes = self.codes(base + suffix)
                self.assertTrue('CREDENTIAL_LOG_FLOW' in codes, 'approved node lost log taint')
                self.assertTrue('CREDENTIAL_LITERAL' not in codes, 'log control did not reach classified declaration')

    def test_sensitive_alias_and_same_line_secret_are_still_findings(self):
        _, value = self.current_source()
        literal = repr(value)
        for source in ('PASSWORD = ' + literal + '\nAPI_KEY = PASSWORD',
                       'PASSWORD = ' + literal + '; API_KEY = "synthetic-private-canary"'):
            rows = self.repository_scan(source)
            self.assertTrue(len(rows) == 1 and rows[0]['code'] == 'CREDENTIAL_LITERAL',
                            'one-node classification suppressed another finding')

    def test_json_and_production_fixture_flag_do_not_gain_an_exception(self):
        import credential_guard as guard
        _, value = self.current_source()
        self.assertTrue(bool(guard.scan_json({'password': value})), 'JSON gained a Python-node exception')
        rows = guard.scan_python('PASSWORD = ' + repr(value), fixture=True,
                                 relative_path='getseed-cli/wifi_download_probe.py')
        self.assertTrue(bool(rows), 'production parameter became a synthetic fixture allowance')

    def test_target_absent_empty_or_unknown_name_keeps_old_strict_semantics(self):
        import credential_guard as guard
        from unittest.mock import patch
        _, value = self.current_source()
        for source in ('', 'pass', 'unrelated = ' + repr(value), 'PASSWORD = explicit_parameter()'):
            contextual = guard.scan_python(source, relative_path='getseed-cli/wifi_download_probe.py')
            ordinary = guard.scan_python(source)
            self.assertTrue(contextual == ordinary, 'nonmatching source acquired a new policy result')
        with tempfile.TemporaryDirectory() as temp, patch.object(guard, 'repository_paths', return_value=[]):
            self.assertTrue(not guard.scan_repository(Path(temp)), 'missing target became a forced mismatch')

    def test_synthetic_rule_seam_does_not_replace_production_binding(self):
        import credential_guard as guard
        from unittest.mock import patch
        canary = 'synthetic-owner-parameter-canary'
        source = 'PASSWORD = ' + repr(canary)
        self.assertTrue(bool(self.codes(source)), 'synthetic value entered production rule')
        rule = dict(guard._OWNER_APPROVED_PARAMETERS[0])
        rule['value_digest'] = guard._parameter_digest(rule, canary)
        with patch.object(guard, '_OWNER_APPROVED_PARAMETERS', (rule,)):
            self.assertTrue(not self.codes(source), 'private mechanism control did not match')
            self.assertTrue('CREDENTIAL_LOG_FLOW' in self.codes(source + '\nprint(PASSWORD)'),
                            'private mechanism control disabled taint')
        self.assertTrue(bool(self.codes(source)), 'private rule patch escaped its scope')

    def test_malformed_rule_fields_and_duplicates_fail_closed_with_safe_code(self):
        import credential_guard as guard
        from unittest.mock import patch
        _, value = self.current_source()
        source = 'PASSWORD = ' + repr(value)
        rule = dict(guard._OWNER_APPROVED_PARAMETERS[0])
        cases = [None, (), [rule], (rule, rule)]
        class NonExactText(str):
            pass
        changed = dict(rule, rule_id=NonExactText('KCG-OADP-001')); cases.append((changed,))
        for key, replacement in (('schema', True), ('rule_id', 'other'), ('category', 'other'),
                                 ('path', 'other.py'), ('symbol', 'API_KEY'), ('value_type', 'bytes'),
                                 ('value_digest', False), ('value_digest', 'invalid'), ('policy_ref', 'other')):
            changed = dict(rule); changed[key] = replacement; cases.append((changed,))
        changed = dict(rule); changed.pop('value_digest'); cases.append((changed,))
        changed = dict(rule, extra='synthetic-private-canary'); cases.append((changed,))
        for index, rules in enumerate(cases):
            with self.subTest(case=index), patch.object(guard, '_OWNER_APPROVED_PARAMETERS', rules):
                codes = self.codes(source)
                self.assertTrue('OWNER_APPROVED_RULE_INVALID' in codes, 'malformed rule failed open')
                self.assertTrue('CREDENTIAL_LITERAL' in codes, 'malformed rule hid strict finding')

    def test_matcher_exception_is_fixed_failure_and_retains_strict_finding(self):
        import credential_guard as guard
        from unittest.mock import patch
        _, value = self.current_source()
        with patch.object(guard, '_parameter_digest', side_effect=RuntimeError('synthetic-private-canary')):
            codes = self.codes('PASSWORD = ' + repr(value))
        self.assertTrue('OWNER_APPROVED_RULE_INVALID' in codes and 'CREDENTIAL_LITERAL' in codes,
                        'matcher exception became empty success')

    def test_cli_redacts_value_canary_fingerprint_source_and_parser_errors(self):
        import contextlib
        import io
        import json
        import credential_guard as guard
        from unittest.mock import patch
        _, value = self.current_source()
        canary = 'synthetic-private-cli-canary'
        sources = ('PASSWORD = ' + repr(value) + '; API_KEY = ' + repr(canary),
                   'PASSWORD = ' + repr(value) + '\n(')
        for index, source in enumerate(sources):
            with self.subTest(case=index), tempfile.TemporaryDirectory() as temp:
                root = Path(temp); relative = Path('getseed-cli/wifi_download_probe.py')
                path = root / relative; path.parent.mkdir(); path.touch(mode=0o600)
                def supplied(actual, *args, **kwargs):
                    if actual == path: return source
                    raise AssertionError('unexpected source read')
                with patch.object(guard, 'repository_paths', return_value=[relative]), \
                        patch.object(Path, 'read_text', supplied), \
                        patch.object(sys, 'argv', ['credential_guard.py', '--root', str(root)]), \
                        contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
                    code = guard.main()
                output = out.getvalue() + err.getvalue()
                forbidden = (value, canary, guard._OWNER_APPROVED_PARAMETERS[0]['value_digest'], source)
                self.assertTrue(all(token not in output for token in forbidden), 'sensitive data reached CLI output')
                self.assertTrue(code == 1 and json.loads(out.getvalue())['status'] == 'FAIL', 'CLI did not fail safely')

    def test_rule_and_enumeration_cli_failures_do_not_echo_exception_or_digest(self):
        import contextlib
        import io
        import json
        import credential_guard as guard
        from unittest.mock import patch
        _, value = self.current_source()
        canary = 'synthetic-private-rule-canary'
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); relative = Path('getseed-cli/wifi_download_probe.py')
            path = root / relative; path.parent.mkdir(); path.touch(mode=0o600)
            source = 'PASSWORD = ' + repr(value)
            for index in (0, 1):
                with self.subTest(case=index), \
                        patch.object(sys, 'argv', ['credential_guard.py', '--root', str(root)]), \
                        patch.object(guard, 'repository_paths', side_effect=RuntimeError(canary) if index else None,
                                     return_value=[relative]), \
                        patch.object(Path, 'read_text', return_value=source), \
                        patch.object(guard, '_OWNER_APPROVED_PARAMETERS', None), \
                        contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
                    code = guard.main()
                output = out.getvalue() + err.getvalue()
                self.assertTrue(code == 1 and json.loads(out.getvalue())['status'] == 'FAIL', 'failure became CLI success')
                self.assertTrue(value not in output and canary not in output and
                                guard._OWNER_APPROVED_PARAMETERS[0]['value_digest'] not in output,
                                'rule or enumeration details leaked')

    def test_linked_target_and_unreadable_source_remain_safe_failures(self):
        import credential_guard as guard
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); relative = Path('getseed-cli/wifi_download_probe.py')
            path = root / relative; path.parent.mkdir(); outside = root / 'outside'
            outside.write_text('synthetic-private-source-canary'); path.symlink_to(outside)
            with patch.object(guard, 'repository_paths', return_value=[relative]), \
                    patch.object(Path, 'read_text', side_effect=AssertionError('link must not be read')):
                rows = guard.scan_repository(root)
            self.assertTrue(len(rows) == 1 and rows[0]['code'] == 'UNSAFE_SOURCE_PATH', 'linked target was classified')
            path.unlink(); path.touch(mode=0o600)
            with patch.object(guard, 'repository_paths', return_value=[relative]), \
                    patch.object(Path, 'read_text', side_effect=ValueError('synthetic-private-source-canary')):
                rows = guard.scan_repository(root)
            self.assertTrue(len(rows) == 1 and rows[0]['code'] == 'SOURCE_PARSE_FAILED', 'read failure became success')


if __name__=='__main__':unittest.main()
