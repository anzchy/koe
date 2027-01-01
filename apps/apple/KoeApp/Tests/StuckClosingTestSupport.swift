import Foundation
import KoeDownload
import KoeTransport
@testable import KoeAppCore

/// Bluetooth that does not close any connection while this is shut. It opens by itself after
/// 15 s, so a missing limit fails the test and nothing is left waiting for ever.
///
/// It is also the clock of KoeKit's limit: that is over at once for a closing that is stuck,
/// and never for any other, however slow the computer is.
actor StuckClosing {
    private(set) var isShut = false
    func shut() { isShut = true }
    func open() { isShut = false }

    func pass() async {
        let end = ContinuousClock.now.advanced(by: .seconds(15))
        while isShut, ContinuousClock.now < end { try? await ContinuousClock().sleep(for: .milliseconds(5)) }
        isShut = false
    }

    func wait(_ duration: Duration) async throws {
        if !isShut { try await ContinuousClock().sleep(for: .seconds(600)) }
    }

    nonisolated func radio(over radio: DemoRadio) -> LimitedClosingRadio {
        LimitedClosingRadio(StuckRadio(base: radio, closing: self), wait: { try await self.wait($0) })
    }
}

private struct StuckRadio: BluetoothRadio {
    let base: DemoRadio
    let closing: StuckClosing
    func availability() async -> BluetoothAvailability { await base.availability() }
    func waitForAuthorization() async -> BluetoothAvailability { await base.waitForAuthorization() }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) async throws {
        try await base.scan(generation: generation, report: report)
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        StuckLink(base: try await base.connect(id: id, generation: generation), closing: closing)
    }
}

private struct StuckLink: BluetoothConnection {
    let base: any BluetoothConnection
    let closing: StuckClosing
    var generation: UUID { base.generation }
    func writeAuthentication(_ bytes: Data) async throws -> SendOutcome { try await base.writeAuthentication(bytes) }
    func readAuthentication() async throws -> BluetoothPacket { try await base.readAuthentication() }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] { try await base.readOnlyWindow(command: command, body: body) }
    func download(_ request: BluetoothDownloadRequest) async throws -> BluetoothDownloadStart { try await base.download(request) }
    func hotspotLink() async throws -> any HotspotLink { try await base.hotspotLink() }
    func notices() async -> AsyncStream<BluetoothNotice> { await base.notices() }
    func close() async {
        await closing.pass()
        await base.close()
    }
}
