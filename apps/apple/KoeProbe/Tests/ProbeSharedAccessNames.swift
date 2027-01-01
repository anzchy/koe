import Foundation
@_spi(CardAccess) import KoeSession
@_spi(CardAccess) import KoeDownload
@testable import KoeProbeCore

// These implementations moved to KoeKit. The existing probe tests keep their names
// and assertions, and now exercise the shared implementation.
typealias ProbeConnectionAdapter = BluetoothConnectionAdapter
typealias ProbeListingAdapter = BluetoothListingAdapter
typealias ProbeReadFailureCollector = CardReadFailureCollector
typealias ProbeDeadlineClock = CardDeadlineClock
typealias ProbeNativeDownloadLease = CardDownloadLease
typealias ProbeNativeDownloadConnecting = CardDownloadConnecting

func probeDeadline<T: Sendable>(_ duration: Duration, clock: any ProbeDeadlineClock,
                                discard: @escaping @Sendable (T) async -> Void,
                                operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await cardDeadline(duration, clock: clock, discard: discard, operation: operation)
}
extension ProbeNativeDownloadSource {
    init(authorization: ProbeNativeDownloadAuthorization, connector: any ProbeNativeDownloadConnecting) {
        self.init(source: CardDownloadSource(authorization: authorization, connector: connector, observer: nil), timing: nil)
    }
}
