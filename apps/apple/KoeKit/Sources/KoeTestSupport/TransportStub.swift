import Foundation
import KoeTransport

public actor TransportStub: ByteTransport {
    private let outcome: SendOutcome
    private let notifications: [Data]
    private var writes: [Data] = []
    public init(outcome: SendOutcome = .sent, notifications: [Data] = []) {
        self.outcome = outcome; self.notifications = notifications
    }
    public func write(_ bytes: Data) async throws -> SendOutcome { writes.append(bytes); return outcome }
    public func readWindow() async throws -> [Data] { notifications }
    public func capturedWrites() -> [Data] { writes }
}
