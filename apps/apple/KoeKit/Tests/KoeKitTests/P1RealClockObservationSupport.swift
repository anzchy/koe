import Foundation
import KoeTestSupport

// Only the original method uses this window. No replica, queue read after failure,
// task creation, executor canary or inferred queue stage is involved.
struct RealClockObservationWindow: Encodable, Sendable {
    struct Time: Encodable, Sendable {
        let seconds: Int64
        let attoseconds: Int64
        init(_ value: Duration) {
            seconds = value.components.seconds
            attoseconds = value.components.attoseconds
        }
    }
    struct Event: Encodable, Sendable {
        let stage: String
        let real: Time
        let logical: Time?
        // Explicit null keeps the public wire shape closed for every event.
        enum CodingKeys: String, CodingKey { case stage, real, logical }
        func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(stage, forKey: .stage)
            try values.encode(real, forKey: .real)
            if let logical { try values.encode(logical, forKey: .logical) }
            else { try values.encodeNil(forKey: .logical) }
        }
    }
    enum Outcome: String, Encodable, Sendable { case passed, watchdog, otherError }
    let schema = 1
    let suite = "P1TimerDiagnosticTests"
    let method = "realClockFiresWithoutAnyManualAdvance"
    let outcome: Outcome
    let capacity = 64
    let dropped: Int
    let events: [Event]

    init(_ snapshot: TimerDiagnosticSnapshot, outcome: Outcome) {
        self.outcome = outcome
        dropped = min(1_000_000, snapshot.dropped + max(0, snapshot.events.count - 64))
        events = snapshot.events.prefix(64).map {
            Event(stage: $0.stage.rawValue, real: Time($0.real), logical: $0.logical.map(Time.init))
        }
    }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
    func publish() {
        guard let data = try? encoded(), data.count <= 32768 else { return }
        var line = Data("\nKOE_REALCLOCK_WINDOW ".utf8)
        line.append(data); line.append(10)
        // A single bounded write. The snapshot was already frozen under Mutex;
        // stdout delivery can still perturb scheduling after the observed edge.
        FileHandle.standardOutput.write(line)
    }
    func publish(encoded data: Data) {
        guard data.count <= 32768 else { return }
        var line = Data("\nKOE_REALCLOCK_WINDOW ".utf8)
        line.append(data); line.append(10)
        FileHandle.standardOutput.write(line)
    }

}
