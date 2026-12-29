"""CI49R3-F1 RED: public default gating only, no real native fixture execution.

Fresh imports cover runtime and decorator-time platform/tool checks. An entry
sentinel stops before StandardEntryFixture can query tools, compile, or run Swift.
Mocked platform/tool availability is not native acceptance or a fabricated PASS.
"""
import importlib.util
import io
import os
from pathlib import Path
import shutil
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SUBJECT = ROOT / 'tests/test_ci_shared_failure_summary.py'
METHOD = 'test_real_expectation_failure_then_reverted_source_same_standard_entry'
sys.path.insert(0, str(ROOT / '.agents/skills/koe-delegator/scripts'))
import check as local_check

OBSERVATIONS = []


class FixtureEntryReached(Exception):
    """Success of a gating probe, never success of the native causal test."""


class NativeDefaultGateTests(unittest.TestCase):
    def observe(self, *, platform, swift, optin=None):
        entered = []
        calls = []
        name = 'native_gate_subject_' + str(len(OBSERVATIONS))
        spec = importlib.util.spec_from_file_location(name, SUBJECT)
        module = importlib.util.module_from_spec(spec)

        def available(tool, *args, **kwargs):
            calls.append(tool)
            return '/synthetic/toolchain/' + tool if swift and tool in ('swift', 'swiftc', 'xcrun') else None

        def stop(*args, **kwargs):
            entered.append(dict(native=kwargs.get('native')))
            raise FixtureEntryReached()

        with patch.dict(os.environ), patch.object(sys, 'platform', platform), \
             patch.object(shutil, 'which', side_effect=available), \
             patch('subprocess.run', side_effect=AssertionError('native subprocess forbidden in gating test')), \
             patch('subprocess.check_output', side_effect=AssertionError('tool query forbidden in gating test')), \
             patch('subprocess.Popen', side_effect=AssertionError('process creation forbidden in gating test')):
            os.environ.pop('CI_SHARED_FAILURE_NATIVE', None)
            if optin is not None:os.environ['CI_SHARED_FAILURE_NATIVE'] = optin
            # Re-import under the modeled condition so a correct skipUnless on
            # the class/method is evaluated, rather than testing a stale decorator.
            sys.modules[name] = module
            try:
                spec.loader.exec_module(module)
                case = module.NativeSharedFailureIntegrationTests(METHOD)
                with patch.object(module, 'StandardEntryFixture', side_effect=stop):
                    try:
                        case.debug()
                    except FixtureEntryReached:
                        outcome = 'entered'
                    except unittest.SkipTest:
                        outcome = 'skip'
                    except AssertionError:
                        outcome = 'pre-fixture-assertion'
                    else:
                        outcome = 'returned-without-entry'
            finally:
                sys.modules.pop(name, None)
        observed = dict(platform=platform, swift_available=swift, optin=optin,
                        outcome=outcome, fixture_entries=len(entered), availability_queries=calls)
        OBSERVATIONS.append(observed)
        if entered:self.assertEqual(entered, [{'native': True}])
        return observed

    def test_supported_mac_without_environment_flag_enters_native_fixture(self):
        observed = self.observe(platform='darwin', swift=True)
        # SkipTest is explicitly caught inside observe: this must be a real RED
        # assertion failure, not a framework skip or a tool/environment error.
        self.assertEqual(observed['outcome'], 'entered',
                         'supported Mac default must attempt native fixture, not opt-in skip')
        self.assertEqual(observed['fixture_entries'], 1)

    def test_supported_mac_legacy_optin_still_enters_fixture(self):
        observed = self.observe(platform='darwin', swift=True, optin='1')
        self.assertEqual(observed['outcome'], 'entered')
        self.assertEqual(observed['fixture_entries'], 1)

    def test_linux_default_with_swift_skips_without_native_entry(self):
        observed = self.observe(platform='linux', swift=True)
        self.assertEqual(observed['outcome'], 'skip')
        self.assertEqual(observed['fixture_entries'], 0)

    def test_mac_default_without_swift_skips_without_native_entry(self):
        observed = self.observe(platform='darwin', swift=False)
        self.assertEqual(observed['outcome'], 'skip')
        self.assertEqual(observed['fixture_entries'], 0)

    def test_legacy_flag_cannot_make_linux_a_supported_native_platform(self):
        observed = self.observe(platform='linux', swift=True, optin='1')
        self.assertEqual(observed['outcome'], 'skip')
        self.assertEqual(observed['fixture_entries'], 0)

    def test_legacy_flag_cannot_make_missing_swift_a_supported_toolchain(self):
        observed = self.observe(platform='darwin', swift=False, optin='1')
        self.assertEqual(observed['outcome'], 'skip')
        self.assertEqual(observed['fixture_entries'], 0)

    def test_original_python_gate_rejects_a_real_unittest_skip_log(self):
        class PlatformSkipControl(unittest.TestCase):
            def test_platform_skip(self):self.skipTest('synthetic unsupported platform control')
        output = io.StringIO()
        result = unittest.TextTestRunner(stream=output, verbosity=2).run(
            unittest.defaultTestLoader.loadTestsFromTestCase(PlatformSkipControl))
        self.assertEqual(result.testsRun, 1)
        self.assertEqual(len(result.skipped), 1)
        self.assertEqual((len(result.failures), len(result.errors)), (0, 0))
        self.assertTrue(result.wasSuccessful())
        self.assertFalse(local_check.checked_count('python', output.getvalue()))
        self.assertEqual(local_check.counts('python', output.getvalue()), (0, 1))

    def test_original_python_gate_accepts_nonzero_executed_zero_skip_control(self):
        class ExecutedControl(unittest.TestCase):
            def test_python_only(self):self.assertEqual(2 + 2, 4)
        output = io.StringIO()
        result = unittest.TextTestRunner(stream=output, verbosity=2).run(
            unittest.defaultTestLoader.loadTestsFromTestCase(ExecutedControl))
        self.assertEqual(result.testsRun, 1)
        self.assertTrue(result.wasSuccessful()); self.assertEqual(result.skipped, [])
        self.assertTrue(local_check.checked_count('python', output.getvalue()))
        self.assertEqual(local_check.counts('python', output.getvalue()), (1, 0))


if __name__ == '__main__':
    unittest.main()
