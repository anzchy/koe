"""Synthetic logs only: localization is useful without publishing failure payloads."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/ci'))
import apple_check_diagnostics as diagnostics

SECRET = 'SYNTHETIC_PRIVATE_SENTINEL_47'
HEAD = 'a094c469831f5f02d78ad1e4a8ce44a796a5f996'


class AppleCheckDiagnosticsTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.repo = Path(self.temporary.name).resolve()
        self.evidence = self.repo / '.koe-evidence'
        self.evidence.mkdir()
        self.swift = self.repo / 'apps/apple/KoeProbe/Tests/ExampleTests.swift'
        self.swift.parent.mkdir(parents=True)
        self.swift.write_text('@Suite struct ExampleTests {\n    @Test func keepsExistingCopy() {\n        let payload = "'+SECRET+'"\n    }\n}\n')
        self.python = self.repo / 'tests/test_example.py'
        self.python.parent.mkdir()
        self.python.write_text('import unittest\nclass ExampleTests(unittest.TestCase):\n    def test_keeps_copy(self):\n        self.assertEqual("'+SECRET+'", "other")\n')

    def summary(self, rows):
        value = dict(schema=1, status='failed', environment={'head': HEAD}, checks=rows,
                     repo='/private/'+SECRET, command=['echo', SECRET], head='f'*40)
        path = self.evidence / 'ci-apple.json'
        path.write_text(json.dumps(value))
        return path

    def row(self, check, text, **changes):
        path = self.evidence / (check + '.log')
        path.write_text(text)
        row = dict(name=check, status='failed', exit_code=1, evidence=str(path.relative_to(self.repo)), command=[SECRET])
        row.update(changes)
        return row

    def serialized(self, value):
        text = json.dumps(value, sort_keys=True)
        for forbidden in (SECRET, '/private/', str(self.repo), 'Traceback', 'payload=', '"command":', '"argv":'):
            self.assertNotIn(forbidden, text)
        return text

    def test_swift_caught_error_reports_only_exact_approved_empty_type_signatures(self):
        for spelling, expected in (('DownloadTestTimeout()', 'DownloadTestTimeout'),
                                   ('CancellationError()', 'CancellationError')):
            with self.subTest(spelling=spelling):
                self.summary([self.row('koekit-tests',
                    f'✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: Caught error: {spelling}\n')])
                result=diagnostics.diagnose(self.repo)
                record=result['failures'][0]['records'][0]
                self.assertEqual(record.get('issue_kind'),'caught-error')
                self.assertEqual(record.get('exception'),expected)
                self.assertEqual(record['reason'],'SWIFT_ISSUE')
                self.assertEqual(record['source'],{'basename':'ExampleTests.swift','line':3})
                self.serialized(result)

    def test_expectation_payload_mentions_never_become_caught_exception_types(self):
        for payload in (f'payload == "{SECRET}"',
                        'expected error "DownloadTestTimeout()" but no error was thrown',
                        f'"Caught error: CancellationError()" == "{SECRET}"'):
            with self.subTest(payload=payload):
                self.summary([self.row('koekit-tests',
                    f'✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: Expectation failed: {payload}\n')])
                result=diagnostics.diagnose(self.repo)
                record=result['failures'][0]['records'][0]
                self.assertEqual(record.get('issue_kind'),'expectation')
                self.assertNotIn('exception',record)
                self.serialized(result)

    def test_caught_unknown_or_nonempty_values_drop_identifiers_messages_and_paths(self):
        payloads=(SECRET+'()', f'DownloadTestTimeout(token: "{SECRET}")',
                  f'CancellationError(reason: "{SECRET}")', f'DownloadTestTimeout() /private/{SECRET}',
                  f'UnknownError(message: "DownloadTestTimeout() {SECRET}")',
                  'PrivateNamespace.DownloadTestTimeout()', 'DownloadTestTimeoutSuffix()',
                  '"DownloadTestTimeout()"', 'error '+SECRET+' DownloadTestTimeout()')
        for payload in payloads:
            with self.subTest(payload=payload):
                self.summary([self.row('koekit-tests',
                    f'✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: Caught error: {payload}\n')])
                result=diagnostics.diagnose(self.repo)
                record=result['failures'][0]['records'][0]
                self.assertEqual(record.get('issue_kind'),'caught-error')
                self.assertNotIn('exception',record)
                self.serialized(result)
                self.assertNotIn('PrivateNamespace',json.dumps(result))
                self.assertNotIn('DownloadTestTimeoutSuffix',json.dumps(result))

    def test_issue_type_is_not_inferred_from_parameters_comments_or_unsupported_syntax(self):
        lines=(
            f'✘ Test keepsExistingCopy(value:) recorded an issue with 1 argument value → "Caught error: DownloadTestTimeout() {SECRET}" at ExampleTests.swift:3:9: Expectation failed: false',
            '✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: Caught error while saving attachment: DownloadTestTimeout()',
            f'✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: comment="Caught error: DownloadTestTimeout() {SECRET}"',
            '✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: Requirement failed: CancellationError()',
            '✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: unknown DownloadTestTimeout()',
        )
        for line in lines:
            with self.subTest(line=line):
                self.summary([self.row('koekit-tests',line+'\n')])
                result=diagnostics.diagnose(self.repo)
                record=result['failures'][0]['records'][0]
                self.assertEqual(record.get('issue_kind'),'unknown')
                self.assertNotIn('exception',record)
                self.serialized(result)

    def test_issue_detail_requires_verified_reporter_location_and_keeps_other_unknowns(self):
        lines=(
            f'✘ Test keepsExistingCopy() recorded an issue at /private/{SECRET}.swift:3:9: Caught error: DownloadTestTimeout()',
            '✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:9999999:9: Caught error: DownloadTestTimeout()',
            f'✘ Test {SECRET}() recorded an issue at ExampleTests.swift:3:9: Caught error: CancellationError()',
            'payload recorded an issue at ExampleTests.swift:3:9: Caught error: DownloadTestTimeout()',
        )
        for line in lines:
            with self.subTest(line=line):
                self.summary([self.row('koekit-tests',line+'\n')])
                result=diagnostics.diagnose(self.repo)
                record=result['failures'][0]['records'][0]
                self.assertEqual(record.get('issue_kind'),'unknown')
                self.assertNotIn('exception',record)
                self.serialized(result)
        self.summary([self.row('koekit-tests',SECRET+' DownloadTestTimeout()\n')])
        self.assertEqual(diagnostics.diagnose(self.repo)['failures'][0]['records'],[{'reason':'UNKNOWN'}])
        self.summary([self.row('koekit-tests',f'{self.swift}:3:9: error: recorded an issue Caught error: DownloadTestTimeout()\n')])
        record=diagnostics.diagnose(self.repo)['failures'][0]['records'][0]
        self.assertEqual(record['reason'],'SWIFT_COMPILE_ERROR')
        self.assertNotIn('issue_kind',record)
        self.assertNotIn('exception',record)

    def test_typed_issue_records_keep_existing_six_record_and_schema_bounds(self):
        self.swift.write_text(self.swift.read_text()+'\n'*10)
        text=''.join(f'✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:{line}:9: Caught error: DownloadTestTimeout()\n' for line in range(1,8))
        self.summary([self.row('koekit-tests',text)])
        result=diagnostics.diagnose(self.repo)
        self.assertEqual(result['schema'],1)
        self.assertEqual(diagnostics.MAX_RECORDS,6)
        self.assertEqual(len(result['failures'][0]['records']),6)
        self.assertTrue(result['truncated'])
        self.assertTrue(all(record.get('issue_kind')=='caught-error' and record.get('exception')=='DownloadTestTimeout'
                            for record in result['failures'][0]['records']))
        self.serialized(result)

    def test_swift_issue_and_compile_error_localize_only_static_ids_and_sources(self):
        row = self.row('probe-tests',
            f'✘ Test keepsExistingCopy(value:) recorded an issue with 1 argument value → "{SECRET}" at ExampleTests.swift:3:9: Expectation failed: payload={SECRET}\n'
            f'{self.swift}:4:7: error: cannot find "{SECRET}" in scope\n'
            f'✘ Test {SECRET}() recorded an issue at /private/{SECRET}.swift:7:1: {SECRET}\n')
        self.summary([row])
        result = diagnostics.diagnose(self.repo)
        self.assertEqual(result['checkout_head'], HEAD) # environment.head, never source/top-level head.
        records = result['failures'][0]['records']
        self.assertTrue(any(r.get('test_id') == 'keepsExistingCopy' and r.get('reason') == 'SWIFT_ISSUE' for r in records))
        self.assertTrue(any(r.get('source') == {'basename': 'ExampleTests.swift', 'line': 4} and r.get('reason') == 'SWIFT_COMPILE_ERROR' for r in records))
        self.serialized(result)

    def test_python_method_exception_and_location_drop_traceback_values_and_parameters(self):
        self.summary([self.row('python-regressions',
            f'FAIL: test_keeps_copy (test_example.ExampleTests.test_keeps_copy) (payload="{SECRET}")\n'
            'Traceback (most recent call last):\n'
            f'  File "{self.python}", line 4, in test_keeps_copy\n'
            f'    self.assertEqual("{SECRET}", "other")\nAssertionError: {SECRET} /private/{SECRET}\n')])
        result = diagnostics.diagnose(self.repo)
        record = result['failures'][0]['records'][0]
        self.assertEqual(record['test_id'], 'test_example.ExampleTests.test_keeps_copy')
        self.assertEqual(record['exception'], 'AssertionError')
        self.assertEqual(record['source'], {'basename': 'test_example.py', 'line': 4})
        self.serialized(result)

    def test_missing_damaged_oversized_or_invalid_summary_fail_with_stable_codes(self):
        cases = [(None, 'SUMMARY_MISSING'), ('{'+SECRET, 'SUMMARY_INVALID'),
                 (' '* (diagnostics.MAX_SUMMARY_BYTES + 1), 'SUMMARY_TOO_LARGE'),
                 (json.dumps({'schema':1, 'checks':SECRET}), 'SUMMARY_INVALID')]
        for body, expected in cases:
            with self.subTest(expected=expected):
                path = self.evidence / 'ci-apple.json'
                if path.exists(): path.unlink()
                if body is not None: path.write_text(body)
                result = diagnostics.diagnose(self.repo)
                self.assertEqual((result['status'], result['reason']), ('unavailable', expected))
                self.serialized(result)

    def test_log_parent_traversal_absolute_escape_and_symlink_are_rejected(self):
        outside = self.repo.parent / (self.repo.name + '-outside.log')
        outside.write_text(SECRET)
        self.addCleanup(lambda: outside.unlink(missing_ok=True))
        link = self.evidence / 'linked.log'; link.symlink_to(outside)
        directory = self.evidence / 'linked-dir'; directory.symlink_to(outside.parent, target_is_directory=True)
        for path in ('.koe-evidence/../'+outside.name, str(outside), '.koe-evidence/linked.log',
                     '.koe-evidence/linked-dir/'+outside.name, '.koe-evidence/secret.env'):
            with self.subTest(path=path):
                self.summary([dict(name='probe-tests',status='failed',evidence=path)])
                result = diagnostics.diagnose(self.repo)
                self.assertEqual(result['failures'][0]['records'][0]['reason'], 'LOG_PATH_REJECTED')
                self.serialized(result)

    def test_summary_repo_and_evidence_root_links_or_traversal_are_rejected(self):
        self.summary([])
        linked = self.evidence / 'linked.json'; linked.symlink_to(self.evidence / 'ci-apple.json')
        for summary in ('.koe-evidence/../ci-apple.json', str(self.repo.parent / 'outside.json'), '.koe-evidence/linked.json'):
            self.assertEqual(diagnostics.diagnose(self.repo, summary)['reason'], 'SUMMARY_PATH_REJECTED')
        alias = self.repo.parent / (self.repo.name+'-link'); alias.symlink_to(self.repo, target_is_directory=True)
        self.addCleanup(lambda: alias.unlink(missing_ok=True))
        self.assertEqual(diagnostics.diagnose(alias)['reason'], 'REPO_PATH_REJECTED')
        self.assertEqual(diagnostics.diagnose(str(self.repo)+'/../'+self.repo.name)['reason'], 'REPO_PATH_REJECTED')

    def test_only_failed_checks_and_finite_operational_reason_codes_are_emitted(self):
        rows = [self.row('koekit-tests', SECRET, status='passed')]
        reasons = [('dyld: Library not loaded: /private/'+SECRET, 'DYLD_LIBRARY_NOT_LOADED'),
                   ('subprocess.TimeoutExpired: '+SECRET, 'TIMEOUT'),
                   ('error: No such file or directory: '+SECRET, 'PATH_MISSING'),
                   ('CodeSign failed with a nonzero exit code: '+SECRET, 'CODESIGN_FAILURE'),
                   ('swift-frontend: error: Operation not permitted: '+SECRET, 'COMPILER_PERMISSION'),
                   ('foreign exception '+SECRET, 'UNKNOWN')]
        for index, (text, _) in enumerate(reasons):
            row = self.row('probe-tests', text); row['evidence'] = f'.koe-evidence/operational-{index}.log'
            (self.repo / row['evidence']).write_text(text); rows.append(row)
        self.summary(rows)
        result = diagnostics.diagnose(self.repo)
        self.assertEqual(len(result['failures']), len(reasons))
        self.assertEqual([f['records'][0]['reason'] for f in result['failures']], [reason for _,reason in reasons])
        self.serialized(result)

    def test_unknown_check_test_exception_and_string_declarations_are_not_echoed(self):
        self.swift.write_text(self.swift.read_text()+'let text = "@Test func '+SECRET+'() {}"\n// @Test func '+SECRET+'() {}\n')
        self.summary([self.row(SECRET, SECRET), self.row('probe-tests', f'✘ Test {SECRET}() recorded an issue at {SECRET}.swift:4:2: {SECRET}'),
                      self.row('python-regressions', f'ERROR: {SECRET} ({SECRET}.Class.{SECRET})\n{SECRET}: {SECRET}')])
        result = diagnostics.diagnose(self.repo)
        self.assertEqual(result['failures'][0]['check'], 'UNKNOWN')
        self.serialized(result)

    def test_log_and_output_caps_and_missing_log_are_explicit(self):
        oversized = self.row('probe-tests', 'x'*(diagnostics.MAX_LOG_BYTES+1))
        self.summary([oversized])
        self.assertEqual(diagnostics.diagnose(self.repo)['failures'][0]['records'][0]['reason'], 'LOG_TOO_LARGE')
        self.summary([dict(name='probe-tests',status='blocked')])
        self.assertEqual(diagnostics.diagnose(self.repo)['failures'][0]['records'][0]['reason'], 'LOG_NOT_RECORDED')
        rows = [dict(name='probe-tests', status='failed', evidence=f'.koe-evidence/missing-{i}.log') for i in range(40)]
        self.summary(rows); result = diagnostics.diagnose(self.repo)
        self.assertEqual(len(result['failures']), diagnostics.MAX_FAILURES)
        self.assertTrue(result['truncated']); self.assertLess(len(self.serialized(result)), 32768)

    def test_cli_emits_only_json_and_stable_exit_for_malformed_or_invalid_arguments(self):
        for args in (['--repo',str(self.repo)], ['--repo',str(self.repo),'--foreign',SECRET], ['--help']):
            process = subprocess.run([sys.executable,'-B',str(ROOT/'tools/ci/apple_check_diagnostics.py'),*args], capture_output=True,text=True)
            self.assertEqual(process.returncode,1)
            self.assertEqual(process.stderr,'')
            self.serialized(json.loads(process.stdout))

    def test_valid_cli_summary_override_remains_inside_managed_root(self):
        original = self.summary([self.row('probe-tests', 'dyld: Library not loaded: /private/'+SECRET)])
        custom = self.evidence / 'custom.json'; original.rename(custom)
        process = subprocess.run([sys.executable,'-B',str(ROOT/'tools/ci/apple_check_diagnostics.py'), '--repo',str(self.repo), '--summary',str(custom)], capture_output=True,text=True)
        self.assertEqual(process.returncode,0)
        self.assertEqual(process.stderr,'')
        result = json.loads(process.stdout)
        self.assertEqual(result['checkout_head'],HEAD)
        self.assertEqual(result['failures'][0]['records'][0]['reason'],'DYLD_LIBRARY_NOT_LOADED')
        self.serialized(result)

    def test_evidence_root_and_source_symlinks_never_supply_content(self):
        self.summary([self.row('probe-tests','✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:1: '+SECRET)])
        saved = self.repo / 'saved-evidence'; self.evidence.rename(saved)
        self.evidence.symlink_to(saved, target_is_directory=True)
        self.assertEqual(diagnostics.diagnose(self.repo)['reason'],'SUMMARY_PATH_REJECTED')
        self.evidence.unlink(); saved.rename(self.evidence)
        outside = self.repo / 'outside.swift'; outside.write_text(self.swift.read_text())
        self.swift.unlink(); self.swift.symlink_to(outside)
        result = diagnostics.diagnose(self.repo)
        record = result['failures'][0]['records'][0]
        self.assertNotIn('test_id',record)
        self.assertNotIn('source',record)
        self.serialized(result)

    def test_many_issues_are_bounded_and_special_files_are_not_read(self):
        self.swift.write_text('@Suite struct ExampleTests {\n @Test func keepsExistingCopy() {\n'+('  _ = "'+SECRET+'"\n')*100+' }\n}\n')
        text=''.join(f'✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:{line}:1: {SECRET}\n' for line in range(1,101))
        self.summary([self.row('probe-tests',text)])
        result = diagnostics.diagnose(self.repo)
        self.assertEqual(len(result['failures'][0]['records']),diagnostics.MAX_RECORDS)
        self.assertTrue(result['truncated'])
        self.serialized(result)
        import os
        pipe=self.evidence/'pipe.log'; os.mkfifo(pipe)
        self.summary([dict(name='probe-tests',status='failed',evidence='.koe-evidence/pipe.log')])
        self.assertEqual(diagnostics.diagnose(self.repo)['failures'][0]['records'][0]['reason'],'LOG_PATH_REJECTED')

    def test_outside_source_out_of_range_locations_and_argument_strings_are_not_trusted(self):
        self.summary([self.row('probe-tests',
            f'✘ Test keepsExistingCopy(value:) recorded an issue at /private/ExampleTests.swift:3:9: {SECRET}\n'
            f'✘ Test keepsExistingCopy(value:) recorded an issue at ExampleTests.swift:9999999:9: {SECRET}\n')])
        result=diagnostics.diagnose(self.repo)
        self.assertTrue(all('source' not in record for record in result['failures'][0]['records']))
        self.serialized(result)

    def test_hard_links_cannot_import_an_external_log(self):
        import os
        outside=self.repo/'outside.log'; outside.write_text(SECRET)
        linked=self.evidence/'hard.log'; os.link(outside,linked)
        self.summary([dict(name='probe-tests',status='failed',evidence='.koe-evidence/hard.log')])
        result=diagnostics.diagnose(self.repo)
        self.assertEqual(result['failures'][0]['records'][0]['reason'],'LOG_PATH_REJECTED')
        self.serialized(result)

    def test_known_static_check_name_does_not_publish_its_command_or_payload(self):
        self.summary([self.row('command-safety', SECRET)])
        result=diagnostics.diagnose(self.repo)
        self.assertEqual(result['failures'][0],{'check':'command-safety','records':[{'reason':'UNKNOWN'}]})
        self.serialized(result)

    def test_app_test_failures_are_localized_under_their_own_check_name(self):
        self.summary([self.row('koe-app-tests',
            '✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:9: Expectation failed: '+SECRET+'\n')])
        result=diagnostics.diagnose(self.repo)
        self.assertEqual(result['failures'][0]['check'],'koe-app-tests')
        self.assertEqual(result['failures'][0]['records'][0]['source'],{'basename':'ExampleTests.swift','line':3})
        self.serialized(result)

    def test_source_scan_budget_is_explicit_and_an_unverified_head_is_not_substituted(self):
        from unittest.mock import patch
        self.summary([self.row('probe-tests','✘ Test keepsExistingCopy() recorded an issue at ExampleTests.swift:3:1: '+SECRET)])
        with patch.object(diagnostics,'MAX_SOURCE_ENTRIES',1):
            result=diagnostics.diagnose(self.repo)
        self.assertTrue(result['truncated'])
        self.serialized(result)
        path=self.evidence/'ci-apple.json'; value=json.loads(path.read_text())
        value['environment']['head']=SECRET; path.write_text(json.dumps(value))
        result=diagnostics.diagnose(self.repo)
        self.assertEqual(result['reason'],'CHECKOUT_HEAD_UNAVAILABLE')
        self.assertIsNone(result['checkout_head'])
        self.serialized(result)

    def test_no_failed_checks_are_never_invented_from_payload_text(self):
        self.summary([self.row('probe-tests',SECRET,status='passed')])
        result=diagnostics.diagnose(self.repo)
        self.assertEqual(result['reason'],'NO_FAILED_CHECKS')
        self.assertEqual(result['failures'],[])
        self.serialized(result)

    def test_interruption_is_sanitized_without_a_traceback(self):
        import io
        from unittest.mock import patch
        output=io.StringIO()
        with patch.object(diagnostics,'diagnose',side_effect=KeyboardInterrupt), patch('sys.stdout',output):
            code=diagnostics.main([])
        self.assertEqual(code,1)
        result=json.loads(output.getvalue())
        self.assertEqual(result['reason'],'INTERRUPTED')
        self.serialized(result)

    def test_workflow_appends_failure_only_diagnostics_without_weakening_checks(self):
        workflow=json.loads((ROOT/'.github/workflows/koe-delegator.yml').read_text())
        steps=workflow['jobs']['apple-probe']['steps']
        execution=next(s for s in steps if 'tools/ci/ci_plan.py' in s.get('run',''))
        console=next(s for s in steps if s.get('name')=='Sanitized Apple failure diagnostics')
        bundle=next(s for s in steps if s.get('id')=='apple-failure-bundle')
        upload=next(s for s in steps if s.get('uses')=='actions/upload-artifact@v4')
        self.assertEqual(execution['run'], 'python3 -B tools/ci/ci_plan.py --strict-26 --output .koe-evidence/ci-apple.json')
        self.assertNotIn('if',execution)
        self.assertEqual(workflow['jobs']['apple-probe']['runs-on'], 'macos-26')
        self.assertEqual(workflow['permissions'], {'contents':'read'})
        self.assertFalse(steps[0]['with']['persist-credentials'])
        self.assertEqual(console['if'], 'failure()')
        self.assertEqual(console['run'], 'python3 -B tools/ci/apple_check_diagnostics.py')
        self.assertFalse(any('continue-on-error' in step for step in steps))
        condition="failure() && runner.environment == 'github-hosted' && runner.os == 'macOS' && github.event.repository.private == true"
        self.assertEqual(bundle['if'],condition)
        self.assertEqual(upload['if'],condition+" && steps.apple-failure-bundle.outcome == 'success'")
        self.assertEqual(upload['uses'],'actions/upload-artifact@v4')
        self.assertEqual(upload['with']['retention-days'],3)
        self.assertNotIn('include-hidden-files',upload['with'])
        self.assertEqual(diagnostics.BUNDLE_DIRECTORY,'koe-apple-failure-bundle')
        expected={'${{ runner.temp }}/koe-apple-failure-bundle/'+name for name in ('probe-tests.log','python-regressions.log','manifest.json','toolchain.json')}
        self.assertEqual(set(upload['with']['path'].splitlines()),expected)
        self.assertNotIn('*',upload['with']['path'])


class AppleFailureBundleTests(unittest.TestCase):
    setUp = AppleCheckDiagnosticsTests.setUp
    summary = AppleCheckDiagnosticsTests.summary
    row = AppleCheckDiagnosticsTests.row
    serialized = AppleCheckDiagnosticsTests.serialized

    def context(self):
        temp=self.repo/'runner-temp'; temp.mkdir(exist_ok=True)
        home=self.repo/'runner-home'; home.mkdir(exist_ok=True)
        include=self.repo/'sdk/include'; include.mkdir(parents=True,exist_ok=True)
        (include/'Python.h').write_text('synthetic header')
        library=self.repo/'sdk/lib'; library.mkdir(parents=True,exist_ok=True)
        (library/'libpython3.12.dylib').write_text('synthetic library metadata only')
        config={'INCLUDEPY':str(include),'LIBDIR':str(library),'LDLIBRARY':'libpython3.12.dylib',
                'PYTHONFRAMEWORK':'Python','PYTHONFRAMEWORKPREFIX':str(self.repo/'frameworks'),'Py_ENABLE_SHARED':1}
        return dict(failure=True,runner_environment='github-hosted',runner_os='macOS',runner_label='macos-26',private_repo=True,
                    source_head='a459f862b813ec0cdef1bb0cd997ee25c6fca35e',
                    runner_paths={'HOME':str(home),'GITHUB_WORKSPACE':str(self.repo),'RUNNER_TEMP':str(temp)},
                    config_getter=lambda key:config[key],versions_getter=lambda:{'python':'3.12.12','macos':'26.2','swift':'6.2.3','xcode':'26.2','xcode_build':'17C52'})

    def eligible_summary(self, rows):
        path=self.summary(rows)
        value=json.loads(path.read_text());value['environment']['os']='26.2';path.write_text(json.dumps(value))

    def output(self): return self.repo/'runner-temp'/diagnostics.BUNDLE_DIRECTORY

    def bundle_text(self):
        return '\n'.join(path.read_text() for path in self.output().iterdir())

    def test_only_two_failed_logs_generate_new_sanitized_fixed_files_and_manifest(self):
        import hashlib
        raw=(f'{self.swift}:3:9: error: cannot find "{SECRET}" in scope\n'
             f'Authorization: Bearer {SECRET}\nauth_key={"a"*64}\n'
             'error: undefined symbol: _Py_Initialize\n')
        self.eligible_summary([self.row('probe-tests',raw,executed=0),
            self.row('python-regressions',f'FAIL: test_keeps_copy (test_example.ExampleTests.test_keeps_copy)\nAssertionError: 0 != 1\nFAILED (failures=1)\ntoken={SECRET}\n'),
            self.row('koekit-tests',SECRET),self.row('cli-replay',SECRET,status='passed')])
        result=diagnostics.create_bundle(self.repo,**self.context())
        self.assertEqual(result['status'],'created')
        self.assertEqual(set(p.name for p in self.output().iterdir()),{'probe-tests.log','python-regressions.log','manifest.json','toolchain.json'})
        manifest=json.loads((self.output()/'manifest.json').read_text())
        self.assertEqual(set(manifest),{'schema','source_head','checkout_head','logs'})
        self.assertEqual(manifest['checkout_head'],HEAD)
        self.assertEqual(manifest['source_head'],'a459f862b813ec0cdef1bb0cd997ee25c6fca35e')
        self.assertEqual([r['check'] for r in manifest['logs']],['probe-tests','python-regressions'])
        self.assertEqual(manifest['logs'][0]['original_sha256'],hashlib.sha256(raw.encode()).hexdigest())
        self.assertTrue(manifest['logs'][0]['observations']['compiler_error'])
        self.assertEqual(manifest['logs'][1]['observations']['unittest_failures'],1)
        self.assertEqual(set(manifest['logs'][0]),{'check','file','original_sha256','original_bytes','original_lines','retained_lines','truncated','observations'})
        for forbidden in (SECRET,'a'*64,str(self.repo),'Authorization: Bearer '+SECRET): self.assertNotIn(forbidden,self.bundle_text())
        self.assertIn('0 != 1',(self.output()/'python-regressions.log').read_text())
        self.assertIn('_Py_Initialize',(self.output()/'probe-tests.log').read_text())

    def test_hosted_private_failure_and_exact_macos26_conditions_are_all_required(self):
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        from unittest.mock import Mock
        for changes in ({'failure':False},{'runner_environment':'self-hosted'},{'runner_os':'Linux'},
                        {'runner_label':'macos-27'},{'private_repo':False}):
            with self.subTest(changes=changes):
                context=self.context();context.update(changes)
                getter=Mock(side_effect=AssertionError('must not collect'))
                context['config_getter']=getter;context['versions_getter']=getter
                result=diagnostics.create_bundle(self.repo,**context)
                self.assertEqual(result['reason'],'BUNDLE_CONDITIONS_NOT_MET')
                self.assertFalse(self.output().exists());getter.assert_not_called()
        value=json.loads((self.evidence/'ci-apple.json').read_text());value['environment']['os']='27.0';(self.evidence/'ci-apple.json').write_text(json.dumps(value))
        self.assertEqual(diagnostics.create_bundle(self.repo,**self.context())['reason'],'BUNDLE_CONDITIONS_NOT_MET')
        self.assertFalse(self.output().exists())

    def test_passed_or_other_checks_do_not_create_a_bundle(self):
        self.eligible_summary([self.row('probe-tests','error: marker',status='passed'),self.row('koekit-tests','error: marker')])
        result=diagnostics.create_bundle(self.repo,**self.context())
        self.assertEqual(result['reason'],'NO_ELIGIBLE_FAILED_LOGS')
        self.assertFalse(self.output().exists())

    def test_log_traversal_link_and_partial_success_never_publish_a_bundle(self):
        linked=self.evidence/'linked.log';linked.symlink_to(self.swift)
        for path in ('.koe-evidence/../tests/test_example.py','.koe-evidence/linked.log',str(self.swift)):
            with self.subTest(path=path):
                self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n'),
                    dict(name='python-regressions',status='failed',evidence=path)])
                result=diagnostics.create_bundle(self.repo,**self.context())
                self.assertEqual(result['status'],'unavailable')
                self.assertFalse(self.output().exists())

    def test_unknown_binary_or_unsafe_context_declines_without_any_files(self):
        for raw in (SECRET+'\n','error: text\x00'+SECRET,'error: text\x1b]52;'+SECRET):
            with self.subTest(raw_kind=raw[:5]):
                self.eligible_summary([self.row('probe-tests',raw)])
                result=diagnostics.create_bundle(self.repo,**self.context())
                self.assertEqual(result['reason'],'UNSAFE_LOG')
                self.assertFalse(self.output().exists())
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        context=self.context();context['runner_paths']['RUNNER_TEMP']=str(self.repo/'runner-temp/../runner-temp')
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'BUNDLE_CONTEXT_UNSAFE')
        self.assertFalse(self.output().exists())

    def test_head_tail_truncation_is_bounded_and_keeps_both_failure_regions(self):
        raw='error: first marker\n'+('error: no member named _Py_Initialize in struct PyObject\n'*6000)+'error: final marker\n'
        self.eligible_summary([self.row('probe-tests',raw)])
        result=diagnostics.create_bundle(self.repo,**self.context())
        self.assertEqual(result['status'],'created')
        copy=self.output()/'probe-tests.log';data=copy.read_bytes();text=data.decode()
        self.assertLessEqual(len(data),diagnostics.BUNDLE_MAX_BYTES)
        self.assertLessEqual(len(text.splitlines()),diagnostics.BUNDLE_MAX_LINES)
        self.assertIn('first',text);self.assertIn('final',text)
        manifest=json.loads((self.output()/'manifest.json').read_text())
        self.assertTrue(manifest['logs'][0]['truncated'])

    def test_toolchain_has_only_six_config_keys_normalized_paths_and_real_exists_values(self):
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        context=self.context();seen=[];getter=context['config_getter']
        def config(key): seen.append(key);return getter(key)
        context['config_getter']=config
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['status'],'created')
        toolchain=json.loads((self.output()/'toolchain.json').read_text())
        self.assertEqual(set(toolchain),{'schema','versions','sysconfig','candidates'})
        self.assertEqual(set(toolchain['sysconfig']),{'INCLUDEPY','LIBDIR','LDLIBRARY','PYTHONFRAMEWORK','PYTHONFRAMEWORKPREFIX','Py_ENABLE_SHARED'})
        self.assertEqual(seen,['INCLUDEPY','LIBDIR','LDLIBRARY','PYTHONFRAMEWORK','PYTHONFRAMEWORKPREFIX','Py_ENABLE_SHARED'])
        self.assertTrue(toolchain['candidates']['include_python_h']['exists'])
        self.assertTrue(toolchain['candidates']['library']['exists'])
        self.assertFalse(toolchain['candidates']['framework']['exists'])
        self.assertNotIn(str(self.repo),json.dumps(toolchain))
        self.assertEqual(toolchain['versions']['python'],'3.12.12')

    def test_existing_output_or_symlink_temp_is_never_overwritten_or_uploaded(self):
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        context=self.context();self.output().mkdir();old=self.output()/'old.log';old.write_text(SECRET)
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'BUNDLE_OUTPUT_EXISTS')
        self.assertEqual(old.read_text(),SECRET)
        import shutil
        shutil.rmtree(self.output());temp=self.repo/'runner-temp';saved=self.repo/'real-temp';temp.rename(saved);temp.symlink_to(saved,target_is_directory=True)
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'BUNDLE_CONTEXT_UNSAFE')


    def test_cli_bundle_preserves_console_and_reports_success_only_after_generation(self):
        import io
        from unittest.mock import patch
        self.eligible_summary([self.row('probe-tests',f'{self.swift}:3:9: error: cannot find "{SECRET}" in scope\n')])
        context=self.context();output=io.StringIO()
        args=['--repo',str(self.repo),'--bundle','--failure','--runner-environment','github-hosted',
              '--runner-os','macOS','--runner-label','macos-26','--private-repo','true','--source-head',context['source_head']]
        with patch.object(diagnostics,'selected_runner_paths',return_value=context['runner_paths']), \
             patch.object(diagnostics.sysconfig,'get_config_var',side_effect=context['config_getter']), \
             patch.object(diagnostics,'collect_versions',side_effect=context['versions_getter']),patch('sys.stdout',output):
            code=diagnostics.main(args)
        self.assertEqual(code,0)
        result=json.loads(output.getvalue());self.serialized(result)
        self.assertEqual(result['checkout_head'],HEAD)
        self.assertEqual(result['bundle']['status'],'created')
        self.assertEqual(result['failures'][0]['check'],'probe-tests')

    def test_cli_declines_public_repo_and_reads_only_three_runner_path_keys(self):
        import io
        from unittest.mock import patch
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        output=io.StringIO()
        with patch.object(diagnostics.sysconfig,'get_config_var',side_effect=AssertionError('not allowed')),patch('sys.stdout',output):
            code=diagnostics.main(['--repo',str(self.repo),'--bundle','--failure','--runner-environment','github-hosted',
                '--runner-os','macOS','--runner-label','macos-26','--private-repo','false'])
        self.assertEqual(code,1)
        result=json.loads(output.getvalue());self.serialized(result)
        self.assertEqual(result['bundle']['reason'],'BUNDLE_CONDITIONS_NOT_MET')
        seen=[]
        class SelectedKeys:
            def get(self,key,default):
                if key not in ('HOME','GITHUB_WORKSPACE','RUNNER_TEMP'): raise AssertionError('extra environment key')
                seen.append(key);return '/synthetic/'+key
        diagnostics.selected_runner_paths(SelectedKeys())
        self.assertEqual(seen,['HOME','GITHUB_WORKSPACE','RUNNER_TEMP'])

    def test_candidate_exists_changes_when_the_synthetic_library_is_removed(self):
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        context=self.context();(self.repo/'sdk/lib/libpython3.12.dylib').unlink()
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['status'],'created')
        toolchain=json.loads((self.output()/'toolchain.json').read_text())
        self.assertFalse(toolchain['candidates']['library']['exists'])
        self.assertTrue(toolchain['candidates']['include_python_h']['exists'])


    def test_byte_and_line_boundaries_are_both_enforced(self):
        import shutil
        context=self.context()
        for line_count in (1999,2000,2001):
            with self.subTest(lines=line_count):
                self.eligible_summary([self.row('probe-tests','error: value 1\n'*line_count)])
                self.assertEqual(diagnostics.create_bundle(self.repo,**context)['status'],'created')
                manifest=json.loads((self.output()/'manifest.json').read_text())
                self.assertEqual(manifest['logs'][0]['truncated'],line_count > 2000)
                self.assertLessEqual(len((self.output()/'probe-tests.log').read_text().splitlines()),2000)
                shutil.rmtree(self.output())
        raw='error: first marker\n'+('error: '+('expected actual '*100)+'\n')*500+'error: final marker\n'
        self.eligible_summary([self.row('probe-tests',raw)])
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['status'],'created')
        data=(self.output()/'probe-tests.log').read_bytes()
        self.assertLessEqual(len(data),256*1024);self.assertIn(b'first',data);self.assertIn(b'final',data)
        self.assertTrue(json.loads((self.output()/'manifest.json').read_text())['logs'][0]['truncated'])

    def test_oversized_input_duplicate_failed_rows_and_invalid_utf8_never_publish(self):
        context=self.context()
        self.eligible_summary([self.row('probe-tests','x'*(diagnostics.BUNDLE_INPUT_BYTES+1))])
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'LOG_TOO_LARGE')
        self.assertFalse(self.output().exists())
        row=self.row('probe-tests','error: value 1\n');self.eligible_summary([row,row])
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'SUMMARY_INVALID')
        self.assertFalse(self.output().exists())
        self.eligible_summary([row]);(self.evidence/'probe-tests.log').write_bytes(b'error: \xff')
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'UNSAFE_LOG')
        self.assertFalse(self.output().exists())

    def test_structured_toolchain_never_hides_unknown_text_and_actual_os_is_checked(self):
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        context=self.context();original=context['config_getter']
        context['config_getter']=lambda key: SECRET if key in ('LDLIBRARY','PYTHONFRAMEWORK') else original(key)
        versions=context['versions_getter']();versions['message']=SECRET;versions['python']=SECRET
        context['versions_getter']=lambda:versions
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['status'],'created')
        self.assertNotIn(SECRET,self.bundle_text())
        toolchain=json.loads((self.output()/'toolchain.json').read_text())
        self.assertIsNone(toolchain['versions']['python']);self.assertNotIn('message',toolchain['versions'])
        self.assertIsNone(toolchain['candidates']['library']['exists'])
        import shutil
        shutil.rmtree(self.output());versions['macos']='27.0.1'
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'BUNDLE_CONDITIONS_NOT_MET')
        self.assertFalse(self.output().exists())

    def test_executed_zero_is_not_used_to_invent_a_compiler_failure(self):
        self.eligible_summary([self.row('python-regressions','FAIL: test_keeps_copy (test_example.ExampleTests.test_keeps_copy)\nAssertionError: 0 != 1\nFAILED (failures=1)\n',executed=0)])
        self.assertEqual(diagnostics.create_bundle(self.repo,**self.context())['status'],'created')
        observations=json.loads((self.output()/'manifest.json').read_text())['logs'][0]['observations']
        self.assertFalse(observations['compiler_error']);self.assertEqual(observations['unittest_failures'],1)

    def test_source_snippets_commands_and_unlabelled_secret_words_are_not_uploaded(self):
        raw=(f'{self.swift}:3:9: error: cannot find {SECRET} in scope\n'
             f'  3 | let value = "{SECRET}"\n'
             f'Failed frontend command: cd /private/{SECRET} --token={SECRET}\n'
             f'AssertionError: "{SECRET}" != "secret"\n')
        self.eligible_summary([self.row('probe-tests',raw)])
        self.assertEqual(diagnostics.create_bundle(self.repo,**self.context())['status'],'created')
        text=(self.output()/'probe-tests.log').read_text()
        self.assertNotIn(SECRET,text);self.assertNotIn('let value',text);self.assertNotIn('/private/',text)
        self.assertIn('SOURCE_CONTEXT_REDACTED',text);self.assertIn('COMMAND_REDACTED',text)
        self.assertNotIn('"secret"',text)

    def test_output_write_failure_removes_only_new_owned_files(self):
        from unittest.mock import patch
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        context=self.context();real_open=diagnostics.os.open
        def fail(name,flags,*args,**kwargs):
            if name == 'toolchain.json': raise OSError('synthetic disk fault '+SECRET)
            return real_open(name,flags,*args,**kwargs)
        with patch.object(diagnostics.os,'open',side_effect=fail):
            result=diagnostics.create_bundle(self.repo,**context)
        self.assertEqual(result['status'],'unavailable');self.assertFalse(self.output().exists())
        self.serialized(result)


    def test_quoted_paths_are_normalized_once_and_hex_and_parameter_values_are_masked(self):
        context=self.context();hex_value='0123456789abcdef'*2
        raw=(f'FAIL: test_keeps_copy (test_example.ExampleTests.test_keeps_copy)\n'
             f'  File "{self.python}", line 4, in test_keeps_copy\n'
             f'  File "{context["runner_paths"]["HOME"]}/{SECRET}/{hex_value}/Python.h", line 1\n'
             f'✘ Test case passing 1 argument value → 7654321 to keepsExistingCopy() started.\n'
             'AssertionError: 0 != 1\n')
        self.eligible_summary([self.row('python-regressions',raw)])
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['status'],'created')
        text=(self.output()/'python-regressions.log').read_text()
        self.assertIn('<WORKSPACE>/tests/test_example.py',text)
        self.assertNotIn('<WORKSPACE><ABS>',text)
        self.assertNotIn(hex_value,text);self.assertNotIn(SECRET,text);self.assertNotIn('7654321',text)
        self.assertIn('PARAMETER_CASE_REDACTED',text)

    def test_version_collector_uses_only_fixed_version_commands_and_emits_no_raw_output(self):
        from unittest.mock import patch
        output=[subprocess.CompletedProcess([],0,'Apple Swift version 6.2.3\n'+SECRET,'private '+SECRET),
                subprocess.CompletedProcess([],0,'Xcode 26.2\nBuild version 17C52\n'+SECRET,'private '+SECRET)]
        with patch.object(diagnostics.subprocess,'run',side_effect=output) as run, \
             patch.object(diagnostics.platform,'python_version',return_value='3.12.12'), \
             patch.object(diagnostics.platform,'mac_ver',return_value=('26.2',(),'')):
            versions=diagnostics.collect_versions()
        self.assertEqual(versions,{'python':'3.12.12','macos':'26.2','swift':'6.2.3','xcode':'26.2','xcode_build':'17C52'})
        self.assertEqual([call.args[0] for call in run.call_args_list],
                         [['/usr/bin/xcrun','swift','--version'],['/usr/bin/xcodebuild','-version']])
        self.assertNotIn(SECRET,json.dumps(versions))

    def test_invalid_sha_or_unsafe_config_never_enters_a_manifest(self):
        context=self.context()
        self.eligible_summary([self.row('probe-tests','error: undefined symbol: _Py_Initialize\n')])
        bad=dict(context,source_head=SECRET)
        self.assertEqual(diagnostics.create_bundle(self.repo,**bad)['reason'],'BUNDLE_CONTEXT_UNSAFE')
        self.assertFalse(self.output().exists())
        original=context['config_getter'];context['config_getter']=lambda key: '/synthetic/../'+SECRET if key == 'INCLUDEPY' else original(key)
        self.assertEqual(diagnostics.create_bundle(self.repo,**context)['reason'],'UNSAFE_TOOLCHAIN')
        self.assertFalse(self.output().exists())


    def test_repository_referenced_compiler_symbols_survive_but_literal_forgery_does_not(self):
        source=self.repo/'tools/p0/ReadOnlyLauncher.m';source.parent.mkdir(parents=True)
        source.write_text('void synthetic(void) { Py_SetProgramName(); }\nconst char *payload = "Py_'+SECRET+'";\nint x=\'Py_'+SECRET+'\';\n')
        raw=(f'{source}:1:3: error: call to undeclared identifier \'Py_SetProgramName\'\n'
             f'{source}:2:3: error: cannot find \'Py_{SECRET}\' in scope\n')
        self.eligible_summary([self.row('python-regressions',raw)])
        self.assertEqual(diagnostics.create_bundle(self.repo,**self.context())['status'],'created')
        text=(self.output()/'python-regressions.log').read_text()
        self.assertIn('Py_SetProgramName',text)
        self.assertIn('ReadOnlyLauncher.m',text)
        self.assertNotIn(SECRET,text)
        self.assertNotIn('const char',text)


if __name__ == '__main__': unittest.main()
