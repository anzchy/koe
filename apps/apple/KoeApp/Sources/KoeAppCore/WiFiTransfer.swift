import Foundation
import KoeDownload
import KoeTransport
import os

/// How a card is reached over Wi-Fi. Tests use this Mac's loopback; the app the defaults.
struct WiFiRoute: Sendable {
    var network: any WiFiByteConnecting = LocalNetworkConnector()
    var endpoint: @Sendable () async throws -> WiFiEndpoint = { try WiFiEndpoint(cardAddress: CardRange.address) }
    var hotspot = HotspotTiming()
    /// Asked for each check of the list, so that tests can let only one of them expire.
    var transfer: @Sendable () -> WiFiDownloadTiming = { WiFiDownloadTiming() }
}

/// Whether a real reply has shown that the other side is the card.
final class CardReply: Sendable {
    private struct State: Sendable {
        var isConfirmed = false
        var tell: (@MainActor @Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var isConfirmed: Bool { state.withLock { $0.isConfirmed } }

    func onConfirm(_ tell: @escaping @MainActor @Sendable () -> Void) { state.withLock { $0.tell = tell } }

    /// Called by KoeKit, which must not be held up.
    func confirm() {
        let tell = state.withLock { state -> (@MainActor @Sendable () -> Void)? in
            state.isConfirmed = true
            return state.tell
        }
        if let tell { Task { await tell() } }
    }
}

/// The recordings that one check of the card's list allows, over one opening of its hotspot.
/// KoeKit decides for each file whether that still holds.
struct ApprovedTransfer: Sendable {
    let connection: CardHotspotConnection
    let source: WiFiDownloadSource
    let approval: WiFiBatchApproval
    let requests: [DownloadRequest]
    let reply: CardReply
    /// The card's serial number, which finds its hotspot login in the keychain. Never shown.
    let account: String
}

/// Gives one approved transfer to `NetworkSwitchModel`. The files themselves are the
/// business of `DownloadModel`.
@MainActor final class WiFiRun: CardHotspot {
    let transfer: ApprovedTransfer
    private weak var downloads: DownloadModel?

    init(_ transfer: ApprovedTransfer, for downloads: DownloadModel) {
        self.transfer = transfer
        self.downloads = downloads
    }

    func open() async throws {
        try await transfer.connection.controller.open()
        // Asked here, so that nobody joins a hotspot that will transfer nothing.
        guard let request = transfer.requests.first else { return }
        switch await transfer.source.verify(request) {
        case .unchanged: break
        case .changed: throw SwitchStopped(ending: stop(.expired))
        case .unknown: throw SwitchStopped(ending: stop(.hotspotLost))
        }
    }

    func lost() async -> SwitchEnding? {
        await transfer.connection.controller.isOpen ? nil : stop(.hotspotLost)
    }

    func check() async -> CardCheck {
        let check = CardCheck(await transfer.source.checkPort())
        if case .over(let ending) = check { _ = stop(ending) }
        return check
    }

    func use(onCard: @escaping @MainActor @Sendable () -> Void) async {
        transfer.reply.onConfirm(onCard)
        await downloads?.transfer(over: self)
    }

    func close() async -> HotspotClosure {
        await transfer.connection.controller.close()
    }

    func closed(_ closure: HotspotClosure) async {
        switch closure {
        case .closed, .notOpened, .unknown(.connectionLost):
            // Nothing more can be asked of this connection, and the list needs a new one.
            await transfer.connection.end()
            downloads?.hotspotClosed(self, HotspotEnd(closure), isOver: true)
        case .stillOpen, .unknown: downloads?.hotspotClosed(self, HotspotEnd(closure), isOver: false)
        }
    }

    var canClose: Bool { !transfer.connection.isGone }

    func unused() { downloads?.hotspotUnused(self) }

    private func stop(_ ending: SwitchEnding) -> SwitchEnding {
        downloads?.hotspotStopped(self, ending == .expired ? .approvalExpired : .hotspotLost)
        return ending
    }
}

extension CardCheck {
    init(_ check: WiFiPortCheck) {
        switch check {
        case .reachable: self = .reachable
        case .refused: self = .refused
        case .timedOut: self = .timedOut
        case .wifiUnavailable: self = .notOverWiFi
        case .localNetworkDenied: self = .localNetworkDenied
        case .reselectRequired: self = .over(.expired)
        case .hotspotNotOpen: self = .over(.hotspotLost)
        case .unknown, .cancelled, .busy: self = .unreachable
        }
    }
}
