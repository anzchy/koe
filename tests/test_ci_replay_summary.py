"""Only public contract IDs and strictly enumerated record fields may reach logs."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'tools/ci'))
from replay_summary import summarize


class ReplaySummaryTests(unittest.TestCase):
    def lines(self):
        cases=json.loads((ROOT/'contracts/p0/v1/receive.json').read_text())['lists']
        result=[]
        for row in cases:
            decision='accept' if row['accept'] else 'reject'
            detail='entries='+str(row['count']) if row['accept'] else 'reason=invalidList'
            result.append(f'PASS {row["id"]} expected={decision} observed={decision} {detail}')
        result.append('Lists: 9/9 matched. Download/Ogg vectors: 44 deferred to ticket 04.')
        return result
    def run_log(self,lines,exit_code=0):
        with tempfile.TemporaryDirectory() as temp:
            path=Path(temp)/'log';path.write_text('\n'.join(lines)+'\n')
            return summarize(ROOT/'contracts/p0/v1/receive.json',path,exit_code)
    def test_preserves_current_success_record_format(self):
        lines=self.lines();output,code=self.run_log(lines)
        self.assertEqual(code,0)
        self.assertEqual(output,lines)
    def execution_failure(self,reason):
        for declaration in ('FAIL','PASS'):
            lines=self.lines()
            lines=[(f'{declaration} timeout expected=reject observed=reject reason={reason}' if line.startswith('PASS timeout ') else line) for line in lines]
            lines[-1]='Lists: 8/9 matched. Download/Ogg vectors: 44 deferred to ticket 04.'
            output,code=self.run_log(lines)
            self.assertEqual(code,1)
            self.assertIn(f'FAIL timeout expected=reject observed=reject reason={reason}',output)
            self.assertFalse(any(line.startswith('PASS timeout ') for line in output))
    def test_transport_execution_failure_cannot_become_expected_rejection_pass(self):
        self.execution_failure('transportFailure')
    def test_unexpected_execution_failure_cannot_become_expected_rejection_pass(self):
        self.execution_failure('unexpectedFailure')
    def test_unknown_ids_reasons_paths_payload_and_extra_fields_never_echo(self):
        planted='synthetic-sensitive-replay-marker'
        bad=['FAIL foreign-id expected=accept observed=reject reason=invalidList',
             'FAIL timeout expected=reject observed=reject reason='+planted,
             'PASS timeout expected=reject observed=reject reason=timeout payload='+planted,
             '/private/synthetic-path/'+planted]
        output,code=self.run_log(self.lines()+bad)
        self.assertEqual(code,1)
        for value in ('foreign-id','/private/synthetic-path',planted,'payload='):
            self.assertTrue(value not in '\n'.join(output),'unapproved replay output was printed')
    def test_missing_or_duplicate_cases_cannot_pass(self):
        for lines in (self.lines()[1:],self.lines()+[self.lines()[0]]):
            output,code=self.run_log(lines)
            self.assertEqual(code,1)

    def test_explicit_cli_fail_is_never_upgraded_to_pass(self):
        lines=[line.replace('PASS timeout ','FAIL timeout ') for line in self.lines()]
        lines[-1]='Lists: 8/9 matched. Download/Ogg vectors: 44 deferred to ticket 04.'
        output,code=self.run_log(lines)
        self.assertEqual(code,1)
        self.assertIn('FAIL timeout expected=reject observed=reject reason=invalidList',output)


if __name__=='__main__':unittest.main()
