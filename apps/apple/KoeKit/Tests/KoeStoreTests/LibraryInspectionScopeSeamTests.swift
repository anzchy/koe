#if os(macOS)
import Foundation
import Testing
@testable import KoeStore

private enum InspectionScopeAbort: Error { case beforeFirstAudioFDUse }
private final class InspectionScopeObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []
    func record(_ available: Bool) { lock.lock(); values.append(available); lock.unlock() }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return values.count }
}

@Suite(.storeExecutor) struct LibraryInspectionScopeSeamTests {
    @Test func inspectionAudioUseBoundaryRequiresReleaseLockThenAbortsBeforeUnsafeAccess() async throws {
        let fixture = try C1Fixture(), observations = InspectionScopeObservation()
        let hooks = LibraryIdentityTestHooks(inspection: { available in
            observations.record(available)
            // Deterministic single-caller case: NSLock.try actually acquired the
            // lock on RED, so no release/inspection scope protects the next use.
            // Record the independent expectation then ABORT before fstatat.
            #expect(!available, "The inspection must retain its release lock across the upcoming audioFD operations")
            throw InspectionScopeAbort.beforeFirstAudioFDUse
        })
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: hooks)
        let location = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try fixture.bytes.write(to: location, options: .withoutOverwriting)
        await #expect(throws: StoreIssue.storageUnavailable) { _ = try await library.registerCompleteCopy(fixture.registration) }
        #expect(observations.count() == 1)
        #expect(try await library.registration(for: fixture.registration.operationID) == nil)
        #expect(try Data(contentsOf: location) == fixture.bytes)
        await library.close()
    }

    @Test func noInspectionObserverRetainsRealRegistrationBehavior() async throws {
        let fixture = try C1Fixture(), library = try await KoeLibrary.open(.createNew(fixture.root))
        let location = fixture.root.location.appendingPathComponent(fixture.registration.copy.relativePath.value)
        try fixture.bytes.write(to: location, options: .withoutOverwriting)
        let registered = try await library.registerCompleteCopy(fixture.registration)
        #expect(registered.registration == fixture.registration)
        #expect(try Data(contentsOf: location) == fixture.bytes)
        await library.close()
    }

    @Test func closedLibraryRefusesBeforeAnyInspectionBoundaryCallback() async throws {
        let fixture = try C1Fixture(), observations = InspectionScopeObservation()
        let hooks = LibraryIdentityTestHooks(inspection: { available in
            observations.record(available); throw InspectionScopeAbort.beforeFirstAudioFDUse
        })
        let library = try await KoeLibrary.open(.createNew(fixture.root), identityTesting: hooks)
        await library.close()
        await #expect(throws: StoreIssue.closed) { _ = try await library.registerCompleteCopy(fixture.registration) }
        #expect(observations.count() == 0)
    }
}
#endif
