"""Real copied retention query + actual shell; native tools remain synthetic."""
import unittest

import test_ci_pr46_host as pr46


class C5C2ShellFixtureTests(unittest.TestCase):
    def run_case(self, *args, **kwargs):
        return pr46.PR46ShellApplicabilityTests().run_case(*args, **kwargs)

    def test_real_query_distinguishes_legacy_and_retention_before_host_consumer(self):
        for retention, query_code in [('absent', 3), ('present', 0)]:
            with self.subTest(retention=retention):
                process, calls = self.run_case('complete', retention=retention)
                self.assertEqual(process.returncode, 0, process.stdout)
                self.assertEqual([c for c in calls if c[0] == 'retention-query'],
                                 [['retention-query', query_code]])
                self.assertEqual(calls.count(['pr46-bootstrap']), 1)
                query = calls.index(['retention-query', query_code])
                host = calls.index(['pr46-bootstrap'])
                consumer = next(i for i, c in enumerate(calls) if c[0] == 'test')
                self.assertLess(query, host)
                self.assertLess(host, consumer)
                builds = [i for i, c in enumerate(calls) if c[0] == 'build' and 'RetentionProcessHarness' in c]
                self.assertEqual(len(builds), int(retention == 'present'))
                if builds:
                    self.assertLess(builds[0], consumer)

    def test_retention_source_contract_faults_block_before_host_or_full_tests(self):
        for retention in ('missing-source', 'undeclared'):
            with self.subTest(retention=retention):
                process, calls = self.run_case('complete', retention=retention)
                self.assertEqual(process.returncode, 78)
                self.assertIn('BLOCKED: RETENTION_HELPER_REQUIREMENT_UNAVAILABLE', process.stdout)
                self.assertIn(['retention-query', 1], calls)
                self.assertNotIn(['pr46-bootstrap'], calls)
                self.assertFalse(any(c[0] == 'test' for c in calls))

    def test_missing_or_damaged_real_query_dependency_fails_closed(self):
        for dependency in ('missing', 'damaged'):
            with self.subTest(dependency=dependency):
                process, calls = self.run_case('complete', query_dependency=dependency)
                self.assertEqual(process.returncode, 78)
                self.assertIn('BLOCKED: RETENTION_HELPER_REQUIREMENT_UNAVAILABLE', process.stdout)
                self.assertIn(['retention-query', 1], calls)
                self.assertNotIn(['pr46-bootstrap'], calls)
                self.assertFalse(any(c[0] == 'test' for c in calls))

    def test_missing_or_linked_bootstrap_reaches_exact_host_guard_after_real_query(self):
        for bootstrap in (False, 'symlink'):
            with self.subTest(bootstrap=bootstrap):
                process, calls = self.run_case('complete', bootstrap=bootstrap)
                self.assertEqual(process.returncode, 78)
                self.assertIn(['retention-query', 3], calls)
                self.assertIn('BLOCKED: PR46_HOST_BOOTSTRAP_REQUIRED', process.stdout)
                self.assertNotIn('RETENTION_HELPER_REQUIREMENT_UNAVAILABLE', process.stdout)
                self.assertNotIn(['pr46-bootstrap'], calls)
                self.assertFalse(any(c[0] == 'test' for c in calls))

    def test_incomplete_or_linked_host_inputs_reach_exact_source_guard(self):
        for source in ('partial', 'partial-host', 'symlink', 'dangling'):
            with self.subTest(source=source):
                process, calls = self.run_case(source)
                self.assertEqual(process.returncode, 78)
                self.assertIn(['retention-query', 3], calls)
                self.assertIn('BLOCKED: PR46_HOST_SOURCE_INCOMPLETE_OR_UNSAFE', process.stdout)
                self.assertNotIn('RETENTION_HELPER_REQUIREMENT_UNAVAILABLE', process.stdout)
                self.assertNotIn(['pr46-bootstrap'], calls)
                self.assertFalse(any(c[0] == 'test' for c in calls))


if __name__ == '__main__':
    unittest.main()
