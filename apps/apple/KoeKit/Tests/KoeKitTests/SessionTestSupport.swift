import Foundation
import KoeSession
import KoeTransport

actor SessionManualClock: SessionTimeSource {
    private var value: Duration = .zero
    private var waiters: [UUID: (Duration, CheckedContinuation<Void, any Error>)] = [:]
    func now() async -> Duration { value }
    func sleep(until deadline: Duration) async throws {
        if deadline <= value { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters[id] = (deadline, continuation) }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey: id)?.1.resume(throwing: CancellationError()) }
    func advance(_ delta: Duration, beforeWaking: @Sendable () -> Void = {}) {
        value += delta
        beforeWaking()
        let ready = waiters.filter { $0.value.0 <= value }.map(\.key)
        for id in ready { waiters.removeValue(forKey: id)?.1.resume() }
    }
    func deadlines() -> [Duration] { waiters.values.map(\.0) }
}

struct SessionSyntheticPlan: Sendable {
    var serial = "SYNTHETIC-01"
    var rejectCredential = false
    var invalidCompletion = false
    var informationConflict = false
    var replyGeneration: UUID? = nil
    var authOutcome: SendOutcome = .sent
    var controlOutcome: SendOutcome = .sent
    var controlThrows = false
    var holdReads = false
    var holdControl = false
    var challengeOverride: Data? = nil
    var serialOverride: Data? = nil
    var legacyMissingInformation = false
    var legacyMissingSerial = true
}

actor SessionSyntheticLink: SessionLink {
    nonisolated let generation: UUID
    let plan: SessionSyntheticPlan
    let card: AdvertisedCard
    private let stream: AsyncStream<ConnectionNotice>
    private let continuation: AsyncStream<ConnectionNotice>.Continuation
    private var responses: [Data]
    private var heldRead: CheckedContinuation<GenerationPacket, any Error>?
    private var heldWrite: CheckedContinuation<SendOutcome, any Error>?
    private var authenticationWrites: [Data] = []
    private var controlWrites: [Data] = []
    private var closes = 0
    init(generation: UUID, card: AdvertisedCard, plan: SessionSyntheticPlan) throws {
        self.generation = generation; self.card = card; self.plan = plan
        let pair = AsyncStream.makeStream(of: ConnectionNotice.self)
        stream = pair.stream; continuation = pair.continuation
        var info = SessionEvidenceTests.information(card)
        if plan.informationConflict { info[1] ^= 1 }
        let text = Data(plan.serial.utf8)
        let serial = Data([0x82]) + text + Data(repeating: 0, count: max(0,15-text.count))
        let challenge = Data([0xc2,1,0]) + Data(0..<12) + Data([0])
        var done = Data([0xc3,1,plan.rejectCredential ? 7 : 0,(plan.invalidCompletion || plan.rejectCredential) ? 0 : 1]) + Data(repeating: 0, count: 12)
        if plan.invalidCompletion { done[15] = 1 }
        responses = try [info,plan.serialOverride ?? serial,plan.challengeOverride ?? challenge,done].map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data, request: UUID) async throws -> SendOutcome {
        let logical = try SessionBlockCipher.decrypt(bytes, key: Data(repeating: 0x22, count: 16))
        authenticationWrites.append(logical)
        let expected = Data([0xd2,0x03,0xdf,0x8b,0xa3,0x49,0x06,0xbc,0x64,0xfc,0x51,0x83])
        if logical.first == 0x43 && Data(logical[2..<14]) != expected && responses.count == 1 {
            responses[0] = try SessionBlockCipher.encrypt(Data([0xc3,1,7]) + Data(repeating: 0, count: 13), key: Data(repeating: 0x22, count: 16))
        }
        return plan.authOutcome
    }
    func readAuthentication() async throws -> GenerationPacket {
        if plan.holdReads {
            return try await withCheckedThrowingContinuation { heldRead = $0 }
        }
        guard !responses.isEmpty else { throw ConnectionIssue.invalidReply }
        return GenerationPacket(generation: plan.replyGeneration ?? generation, bytes: responses.removeFirst())
    }
    func finishHeldRead() {
        guard let waiter = heldRead, !responses.isEmpty else { return }
        heldRead = nil
        waiter.resume(returning: GenerationPacket(generation: generation, bytes: responses.removeFirst()))
    }
    func legacyEvidence() async throws -> LegacyDeviceEvidence {
        let text = Data(plan.serial.utf8)
        let serial = plan.legacyMissingSerial ? nil : Data([0x82]) + text + Data(repeating: 0, count: max(0,15-text.count))
        return LegacyDeviceEvidence(generation: generation, deviceInformation: plan.legacyMissingInformation ? nil : SessionEvidenceTests.information(card), serialReply: serial)
    }
    func writeControl(_ bytes: Data, request: UUID) async throws -> SendOutcome {
        controlWrites.append(bytes)
        if plan.controlThrows { throw ConnectionIssue.interrupted }
        if plan.holdControl { return try await withCheckedThrowingContinuation { heldWrite = $0 } }
        return plan.controlOutcome
    }
    func finishHeldWrite() { let c = heldWrite; heldWrite = nil; c?.resume(returning: .sent) }
    func notices() async -> AsyncStream<ConnectionNotice> { stream }
    func emit(_ kind: ConnectionNotice.Kind, generation: UUID? = nil) { continuation.yield(ConnectionNotice(generation: generation ?? self.generation, kind: kind)) }
    func close() async { closes += 1 }
    func closeCount() -> Int { closes }
    func logicalAuthenticationWrites() -> [Data] { authenticationWrites }
    func capturedControlWrites() -> [Data] { controlWrites }
    func hasHeldRead() -> Bool { heldRead != nil }
    func hasHeldWrite() -> Bool { heldWrite != nil }
}

enum SessionConnectPlan: Sendable { case success(SessionSyntheticPlan), failure, held(SessionSyntheticPlan) }
enum SessionScanPlan: Sendable { case cards([AdvertisedCard]), held, failure(ConnectionIssue) }

actor SessionSyntheticAdapter: ConnectionAdapter {
    nonisolated let kind: ConnectionAdapterKind
    private var radio: RadioAvailability
    private var scans: [SessionScanPlan]
    private var connections: [SessionConnectPlan]
    private var permission: CheckedContinuation<RadioAvailability, any Error>?
    private var heldScans: [UUID: CheckedContinuation<(generation: UUID, cards: [AdvertisedCard]), any Error>] = [:]
    private var heldConnects: [UUID: (any SessionLink, CheckedContinuation<any SessionLink, any Error>)] = [:]
    private var scanDurations: [Duration] = []
    private var scannedGenerations: [UUID] = []
    private var links: [SessionSyntheticLink] = []
    private var connectionCalls = 0
    init(kind: ConnectionAdapterKind = .synthetic, radio: RadioAvailability = .available,
         scans: [SessionScanPlan] = [.cards([SessionEvidenceTests.card()])],
         connections: [SessionConnectPlan] = [.success(SessionSyntheticPlan())]) {
        self.kind = kind; self.radio = radio; self.scans = scans; self.connections = connections
    }
    func availability() async -> RadioAvailability { radio }
    func waitForAuthorization() async throws -> RadioAvailability {
        try await withCheckedThrowingContinuation { permission = $0 }
    }
    func authorize(_ state: RadioAvailability) { radio = state; let c = permission; permission = nil; c?.resume(returning: state) }
    func permissionPending() -> Bool { permission != nil }
    func scan(window: Duration, generation: UUID, report: @escaping @Sendable (ConnectionScanEvent) -> Void) async throws {
        scanDurations.append(window); scannedGenerations.append(generation)
        let plan = scans.isEmpty ? .cards([SessionEvidenceTests.card()]) : scans.removeFirst()
        switch plan {
        case .cards(let cards):
            report(.started(generation: generation))
            for card in cards { report(.discovered(generation: generation, card: card)) }
        case .failure(let issue): throw issue
        case .held:
            let reply = try await withCheckedThrowingContinuation { heldScans[generation] = $0 }
            report(.started(generation: reply.generation))
            for card in reply.cards { report(.discovered(generation: reply.generation, card: card)) }
        }
    }
    func finishScan(_ generation: UUID, cards: [AdvertisedCard]) { heldScans.removeValue(forKey: generation)?.resume(returning: (generation,cards)) }
    func connect(to card: AdvertisedCard, generation: UUID) async throws -> any SessionLink {
        connectionCalls += 1
        let plan = connections.isEmpty ? .success(SessionSyntheticPlan()) : connections.removeFirst()
        switch plan {
        case .failure: throw ConnectionIssue.connectionFailed
        case .success(let config):
            let link = try SessionSyntheticLink(generation: generation, card: card, plan: config)
            links.append(link); return link
        case .held(let config):
            let link = try SessionSyntheticLink(generation: generation, card: card, plan: config)
            links.append(link)
            return try await withCheckedThrowingContinuation { heldConnects[generation] = (link,$0) }
        }
    }
    func releaseHeldConnections() {
        let saved = heldConnects; heldConnects.removeAll()
        for (_,pair) in saved { pair.1.resume(returning: pair.0) }
    }
    func allLinks() -> [SessionSyntheticLink] { links }
    func scanWindows() -> [Duration] { scanDurations }
    func scanGenerations() -> [UUID] { scannedGenerations }
    func connectCount() -> Int { connectionCalls }
}

func sessionSyntheticKeys() throws -> SessionKeyMaterial {
    try SessionKeyMaterial(device: Data(repeating: 0x11, count: 16), transport: Data(repeating: 0x22, count: 16))
}

func sessionEventually(_ condition: @escaping @Sendable () async -> Bool) async throws {
    for _ in 0..<10000 { if await condition() { return }; await Task.yield() }
    throw ConnectionIssue.invalidReply
}
