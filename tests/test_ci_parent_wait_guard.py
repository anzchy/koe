"""Real source consumption plus isolated positive/negative Swift source edits."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("parent_wait_guard", ROOT / "tools/ci/test_parent_wait_guard.py")
GUARD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GUARD)
PREFIX = "apps/apple/KoeKit/Tests/KoeStoreTests/"


class ParentWaitGuardTests(unittest.TestCase):
    def test_actual_repository_consumes_current_sources(self):
        self.assertEqual(GUARD.check_repo(ROOT), [])

    def test_actual_repository_new_direct_wait_is_rejected(self):
        # Consume actual source then inject into the SAME reviewed file, so a
        # filename blanket allow would incorrectly pass this negative control.
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            path = repo / (PREFIX + "DownloadRegistrationProcessTests.swift")
            path.parent.mkdir(parents=True)
            path.write_text((ROOT / (PREFIX + path.name)).read_text() + "\nfunc injectedParent() async { let done = DispatchSemaphore(value: 0); done.wait() }\n")
            errors = GUARD.check_repo(repo)
            self.assertTrue(errors)
            self.assertTrue(any(e.get("function") == "injectedParent" for e in errors))

    def test_new_direct_runner_call_cannot_borrow_worker_exception(self):
        source = "func accidentalParent(_ launch: StoreParentLaunch) async throws { _ = try StoreParentProcessSupport.runBlocking(launch) }"
        self.assertTrue(GUARD.check_sources({PREFIX + "DownloadRegistrationProcessTests.swift": source}))
        bare = "func accidentalParent(_ launch: StoreParentLaunch) async throws { _ = try runBlocking(launch) }"
        self.assertTrue(GUARD.check_sources({PREFIX + "StoreParentProcessSupport.swift": bare}))

    def test_async_gate_wait_and_strings_are_not_raw_waits(self):
        source = '''func suspended(_ gate: Gate) async { await gate.wait() }
        func literals() { let text = "Process(); done.wait(); waitUntilExit()" /* waitUntilExit() */ }
        '''
        self.assertEqual(GUARD.check_sources({PREFIX + "FreshAsyncGate.swift": source}), [])

    def test_reviewed_worker_and_dedicated_child_boundaries_are_allowed(self):
        names = ["StoreParentProcessSupport.swift", "C3ChildProcessSupport.swift", "C7ProcessKillTests.swift", "C7RecoverySupport.swift"]
        sources = {PREFIX + name: (ROOT / (PREFIX + name)).read_text() for name in names}
        self.assertEqual(GUARD.check_sources(sources), [])

    def test_mutating_reviewed_worker_requires_new_owner_review(self):
        path = PREFIX + "StoreParentProcessSupport.swift"
        source = (ROOT / path).read_text()
        self.assertIn(".seconds(launch.seconds)", source)
        mutated = source.replace(".seconds(launch.seconds)", ".seconds(launch.seconds + 1)")
        self.assertTrue(GUARD.check_sources({path: mutated}))

    def test_transaction_exception_is_bound_to_exact_event_guard(self):
        path = PREFIX + "StoreTransactionBoundaryTests.swift"
        source = (ROOT / path).read_text()
        self.assertEqual(GUARD.check_sources({path: source}), [])
        fragment = "guard event == .transactionBeforeFinalValidation || event == .transactionAfterFinalValidation else { return }"
        self.assertIn(fragment, source)
        self.assertTrue(GUARD.check_sources({path: source.replace(fragment, "let unrestricted = event")}))

    def test_new_sync_thread_sleep_and_empty_inventory_are_rejected(self):
        self.assertTrue(GUARD.check_sources({PREFIX + "UnexpectedThread.swift": "func parent() async { Thread.sleep(forTimeInterval: 1) }"}))
        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual(GUARD.check_repo(directory), [{"code": "TEST_SOURCE_INVENTORY_EMPTY"}])

    def test_every_store_suite_leaves_the_shared_cooperative_pool(self):
        # One suite left behind would put its synchronous work back on that pool.
        suites = []
        for path in sorted((ROOT / PREFIX).glob("*.swift")):
            for line in GUARD.mask(path.read_text()).splitlines():
                if line.lstrip().startswith("@Suite"):
                    suites.append((path.name, ".storeExecutor" in line))
        self.assertTrue(suites)
        self.assertEqual([name for name, moved in suites if not moved], [])

    def test_heavy_wifi_tests_leave_the_shared_cooperative_pool(self):
        folder = ROOT / "apps/apple/KoeKit/Tests/KoeKitTests"
        for name, declaration in (
            ("WiFiDownloadTests.swift", "@Suite(.ownThreads) struct WiFiDownloadTests"),
            ("WiFiApprovalTests.swift", "@Suite(.ownThreads) struct WiFiApprovalTests"),
            ("HotspotControlTests.swift", "@Test(.ownThreads) func hotspotSenderRefusesEverythingElseBeforeTheLink"),
        ):
            self.assertIn(declaration, GUARD.mask((folder / name).read_text()), name)


if __name__ == "__main__":
    unittest.main()
