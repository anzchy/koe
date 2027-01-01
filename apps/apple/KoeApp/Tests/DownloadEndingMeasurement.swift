import Foundation
import Testing
@testable import KoeAppCore

/// How long it takes to end a batch in which most recordings had no turn yet. It writes a
/// record for each of them. Nothing is required of the time; it is printed.
///
/// A normal run uses three recordings and checks only the result. To measure:
/// `KOE_MEASURE_DOWNLOADS=300 swift test --package-path apps/apple/KoeApp --filter DownloadEndingMeasurement`
/// One after the other, so that neither slows the other down.
@MainActor @Suite(.serialized) struct DownloadEndingMeasurement {
    // The second round finds the cancelled batches of the first one in the task history.
    @Test func cancellingWithMeasuredTime() async throws {
        let fixture = try await DownloadFixture(names, transfer: .stalls(after: 10))
        for round in 1...2 {
            if round > 1 { await fixture.reconnect() }
            let preparing = try await startUntilReceiving(fixture)
            let started = clock.now
            fixture.downloads.cancelAll()
            await fixture.downloads.settle()
            report("cancel-\(round)", preparing, started.duration(to: clock.now))
            #expect(fixture.downloads.phase == .finished(.cancelled) && fixture.downloads.interrupted.isEmpty)
            #expect(fixture.results.allSatisfy { $0 == .cancelled })
        }
        await fixture.app.close()
    }

    @Test func quittingWithMeasuredTime() async throws {
        let fixture = try await DownloadFixture(names, transfer: .stalls(after: 10))
        let preparing = try await startUntilReceiving(fixture)
        let started = clock.now
        let isSettled = await fixture.app.close()
        report("quit", preparing, started.duration(to: clock.now))
        #expect(isSettled && fixture.downloads.phase == .finished(.cancelled))
    }

    private let clock = ContinuousClock()
    private let names: [String] = {
        let wanted = ProcessInfo.processInfo.environment["KOE_MEASURE_DOWNLOADS"].flatMap { Int($0) } ?? 3
        return (0..<min(max(wanted, 2), 1_000)).map { "measured-\($0)" }
    }()

    private func startUntilReceiving(_ fixture: DownloadFixture) async throws -> Duration {
        let started = clock.now
        fixture.start()
        // Ten minutes at most: preparing also writes a record for each recording.
        let isReceiving = await fixture.card.wait(tries: 60_000) {
            fixture.downloads.phase == .running(.receiving) && fixture.downloads.progress.received == 10
        }
        try #require(isReceiving)
        return started.duration(to: clock.now)
    }

    private func report(_ name: String, _ preparing: Duration, _ ending: Duration) {
        print("TASK71_MEASURED case=\(name) recordings=\(names.count) preparing=\(preparing) ending=\(ending)")
    }
}
