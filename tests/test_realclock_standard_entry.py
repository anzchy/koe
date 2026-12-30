"""Baseline-compatible observability RED: real shell/consumers, mock Swift only.

Copy this file alone to the fixed PR63 baseline to test the missing publication
path. It intentionally does not import any proposed API. It does not reproduce
or explain a real MonotonicDownloadClock timeout.
"""
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tests'))
from test_ci_shared_failure_summary import StandardEntryFixture, HEAD

PREFIX = 'KOE_REALCLOCK_SAFE '
METHOD = 'realClockFiresWithoutAnyManualAdvance'
FILE = 'apps/apple/KoeKit/Tests/KoeKitTests/P1TimerDiagnosticTests.swift'


def witness():
    def time(seconds): return dict(seconds=seconds, attoseconds=0)
    return dict(schema=1, suite='P1TimerDiagnosticTests', method=METHOD, outcome='watchdog', capacity=64, dropped=0,
                events=[dict(stage='waitStarted', real=time(0), logical=None),
                        dict(stage='waitFailed', real=time(5), logical=None)])


class RealClockOriginalEntryRegressionTests(unittest.TestCase):
    def fixture(self, failing):
        fixture = StandardEntryFixture(scenario='summary-only' if failing else 'success')
        source = fixture.root / FILE
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_bytes((ROOT / FILE).read_bytes())
        # The old fixture's observer is a CLI executable, not an importable
        # consumer module. This scenario uses the real consumer directly.
        (fixture.ci / 'apple_check_diagnostics.py').write_bytes((ROOT / 'tools/ci/apple_check_diagnostics.py').read_bytes())
        fixture.environment.update(GITHUB_EVENT_NAME='push', GITHUB_SHA=HEAD)
        if failing:
            adapter = fixture.root / 'bin/swift'
            code = adapter.read_text()
            needle = "if args[0]=='test' and shared:\n"
            self.assertEqual(code.count(needle), 1)
            raw = 'KOE_REALCLOCK_WINDOW ' + json.dumps(witness(), separators=(',', ':')) + '\n'
            adapter.write_text(code.replace(needle, needle + ' sys.stdout.write(' + repr(raw) + ')\n'))
        return fixture

    def test_original_failed_shell_preserves_its_window_when_cli_overwrites_log(self):
        with self.fixture(True) as fixture:
            run = fixture.run()
            self.assertEqual(run['process'].returncode, 1)
            self.assertIn('PASS: cli-macos-tests', run['process'].stdout)
            self.assertEqual([row['exit_code'] for row in run['timing'] if row['stage'] == 'test'], [7, 0])
            self.assertFalse(list((fixture.root / 'tmp').glob('koe-apple-ci.*')))
            lines = [line for line in run['process'].stdout.splitlines() if line.startswith(PREFIX)]
            self.assertEqual(len(lines), 1, 'original failed command window must survive withholding/overwrite/cleanup')
            value = json.loads(lines[0][len(PREFIX):])
            self.assertEqual(value['status'], 'available')
            self.assertEqual(value['window'], witness())
            self.assertEqual((value['checkoutHead'], value['sourceHead']), (HEAD, HEAD))

    def test_original_success_does_not_claim_a_failure_window(self):
        with self.fixture(False) as fixture:
            run = fixture.run()
            self.assertEqual(run['process'].returncode, 0)
            self.assertFalse(PREFIX in run['process'].stdout)


if __name__ == '__main__':
    unittest.main()
