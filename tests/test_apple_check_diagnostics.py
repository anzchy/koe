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
        self.assertEqual(steps[-2]['run'], 'python3 -B .agents/skills/koe-delegator/scripts/check.py --profile apple --strict-26 --output .koe-evidence/ci-apple.json')
        self.assertEqual(workflow['jobs']['apple-probe']['runs-on'], 'macos-26')
        self.assertEqual(workflow['permissions'], {'contents':'read'})
        self.assertEqual(steps[-1]['if'], 'failure()')
        self.assertEqual(steps[-1]['run'], 'python3 -B tools/ci/apple_check_diagnostics.py')
        self.assertFalse(any('continue-on-error' in step or 'upload-artifact' in step.get('uses','') for step in steps))


if __name__ == '__main__': unittest.main()
