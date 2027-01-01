import Foundation
import KoeDownload
import KoeProtocol
import KoeSession
import KoeStore
@testable import KoeAppCore

/// Stands in for the system, which tests must not keep awake.
@MainActor final class SleepSpy: IdleSleepBlocking {
    private(set) var isHeld = false
    private(set) var holds = 0
    func hold() {
        if !isHeld { holds += 1 }
        isHeld = true
    }
    func release() { isHeld = false }
}

/// A connected simulated card with a complete list, and a real library in an isolated folder.
@MainActor struct DownloadFixture {
    let folder: TestFolder
    let sleep = SleepSpy()
    let app: AppModel
    let card: CardFixture
    var downloads: DownloadModel { app.downloads }
    var radio: DemoRadio { card.radio }
    var access: LibraryAccess { app.cardCopies as! LibraryAccess }

    /// The first name is the newest recording, so the order is also that of the download.
    init(_ names: [String] = ["one"], in folder: TestFolder? = nil, transfer: DemoTransfer = .whole,
         storage: DownloadStorage = DownloadStorage(), wifi: WiFiRoute = WiFiRoute(), closing: StuckClosing? = nil) async throws {
        self.folder = try folder ?? TestFolder()
        app = AppModel(.standard, place: self.folder.place, controls: nil, sleep: sleep, storage: storage, wifi: wifi)
        var simulated = Synthetic.card
        simulated.recordings = Self.recordings(names)
        card = await CardFixture(cards: [simulated], library: app.cardCopies, candidates: app.downloads.candidates,
                                 closing: closing)
        await card.radio.update { $0.transfer = transfer }
        await app.library.load()
        await card.pair()
        await readList()
    }

    nonisolated static func audio(_ name: String) -> Data { SyntheticRecording.page("KOE-APP-SYNTHETIC-" + name) }

    /// The time depends only on the name, so a recording stays the same in another list.
    nonisolated static func recordings(_ names: [String]) -> DemoRecordings {
        let order = ["new", "one", "two", "three"]
        let entries = names.map { name -> RecordingEntry in
            let minute = 50 - (order.firstIndex(of: name) ?? 9)
            return .synthetic(name, time: "2026010108\(minute)00", bytes: UInt64(audio(name).count))
        }
        let files = names.map { ($0, audio($0)) }
        return DemoRecordings(entries: entries, files: Dictionary(uniqueKeysWithValues: files))
    }

    func readList() async {
        card.model.list.load()
        await card.model.list.settle()
    }

    func reconnect() async {
        await card.connect()
        await readList()
    }

    func choose(_ names: [String]) {
        let chosen = card.model.list.recordings.filter { names.contains($0.entry.originalName) }
        card.model.list.selection = Set(chosen.map(\.id))
    }

    /// Chooses everything when no name is given.
    func start(_ names: String...) {
        if names.isEmpty { card.model.list.selectAllNew() } else { choose(names) }
        downloads.start(from: card.model)
    }

    func download(_ names: String...) async {
        if names.isEmpty { start() } else { choose(names); downloads.start(from: card.model) }
        await downloads.settle()
    }

    func perform(_ action: DownloadAction) async {
        downloads.perform(action)
        await downloads.settle()
    }

    /// Starts and stops at the first request of the check before the first file. What the
    /// card answers can still be changed; `radio.release()` goes on.
    func startUntilFirstCheck() async -> Bool {
        await radio.hold { $0 == .list }
        start()
        while true {
            guard await card.wait(until: { await radio.isHolding }) else { return false }
            if downloads.phase == .running(.checking) { return true }
            await radio.hold { $0 == .list }
            await radio.release()
        }
    }

    var results: [DownloadResult] { downloads.items.map(\.result) }
    var originals: [CardOriginal] { downloads.items.map(\.original) }

    /// What the library says about the recordings on the card now.
    func copies(_ names: [String]) async throws -> [CardCopy?] {
        let entries = Self.recordings(names).entries
        let found = try await access.copies(of: entries, from: .verifiedSerial(Synthetic.card.serial))
        return entries.map { found[$0] }
    }

    /// What is stored about the original of a downloaded recording.
    func storedOutcome(of name: String) async throws -> RetentionVisibleOutcome? {
        let library = try await access.library(), tasks = TaskJournalStore(library: library)
        for batch in try await tasks.batches() {
            for item in try await tasks.history(for: batch.id)?.items ?? [] where item.source.originalName == name {
                guard let attempt = item.currentAttemptID else { continue }
                return try await RetentionObservationStore(library: library).history(for: attempt)?.assessment.outcome
            }
        }
        return nil
    }

    /// Temporary files next to the recordings.
    func temporaries() throws -> [String] {
        let audio = folder.place.directory.appending(path: "audio")
        return try FileManager.default.contentsOfDirectory(atPath: audio.path).filter { $0.hasPrefix(".partial-") }
    }
}

/// Holds whoever comes by until it is opened, and counts them.
actor DownloadGate {
    private(set) var arrivals = 0
    private var isOpen: Bool
    private var held: [CheckedContinuation<Void, Never>] = []
    init(isOpen: Bool = false) { self.isOpen = isOpen }

    func pass() async {
        arrivals += 1
        if !isOpen { await withCheckedContinuation { held.append($0) } }
    }

    func close() { isOpen = false }

    /// Waits for the first one, for a limited time.
    func isReached() async -> Bool {
        for _ in 0..<1_000 where arrivals == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        return arrivals > 0
    }

    func open() {
        isOpen = true
        for waiter in held { waiter.resume() }
        held = []
    }
}

/// Another process that downloads into the library of a test and is killed halfway.
enum KilledDownload {
    enum Failure: Error { case notBuilt, endedEarly }

    /// Returns after the system has confirmed the kill, and with it the end of every lock.
    @MainActor static func run(_ names: [String], in folder: TestFolder) async throws {
        // `swift test` builds it together with the tests.
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let executable = package.appending(path: ".build/debug/DownloadProcessHarness")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.notBuilt }
        let recordings = DownloadFixture.recordings(names).entries.map { "\($0.originalName)|\($0.recordedTime)|\($0.byteCount)" }
        let process = Process(), output = Pipe(), ended = AsyncStream<Void>.makeStream()
        process.executableURL = executable
        process.arguments = [folder.place.directory.path, folder.place.recordFile.path, Synthetic.card.serial] + recordings
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.terminationHandler = { _ in ended.continuation.finish() }
        try process.run()
        try output.fileHandleForWriting.close() // only the other process writes
        var isDownloading = false
        for try await line in output.fileHandleForReading.bytes.lines where line == "DOWNLOADING" {
            isDownloading = true
            break
        }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        for await _ in ended.stream {}
        guard isDownloading, process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL else {
            throw Failure.endedEarly
        }
    }
}

/// The library does not confirm the first registration. The file is complete and published.
actor RefusesFirstRegistration: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    private let base: DownloadRegistrationPolicy
    private var hasRefused = false
    init(_ base: DownloadRegistrationPolicy) { self.base = base }

    func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(context) }
    func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        try await base.validateRequest(context, permit: permit)
    }
    func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                 material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        try await base.prepare(context, permit: permit, material: material)
    }
    func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws {
        try await base.validatePublication(context, permit: permit, plan: plan)
    }
    func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan,
                copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        guard hasRefused else {
            hasRefused = true
            throw StoreIssue.storageUnavailable
        }
        return try await base.commit(context, permit: permit, plan: plan, copy: copy)
    }
    func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        try await base.lookup(context, permit: permit, plan: plan)
    }
    func releaseResources(_ context: ManagedDownloadContext) async { await base.releaseResources(context) }
}

/// Fails at one of its calls, counted from 1, and never again.
actor FailsOnce {
    private let number: Int
    private var calls = 0
    init(at number: Int) { self.number = number }

    func pass() throws {
        calls += 1
        if calls == number { throw StoreIssue.storageUnavailable }
    }
}

/// Answers `false` this many times, then `true`.
actor Refusals {
    private(set) var left: Int
    init(_ count: Int) { left = count }

    func allows() -> Bool {
        guard left > 0 else { return true }
        left -= 1
        return false
    }
}

/// What goes wrong while files are registered, counted over all recordings of a test.
actor RegistrationFaults {
    private var refusals: Int
    private var reviews: Int
    private var failedLookups: Int
    private let gate: DownloadGate

    /// `refusals`: registrations that are not made. `reviews`: made, but reported as not
    /// tidied up. `failedLookups`: questions for the result that get no answer.
    init(refusals: Int = 0, reviews: Int = 0, failedLookups: Int = 0, gate: DownloadGate = DownloadGate(isOpen: true)) {
        self.refusals = refusals
        self.reviews = reviews
        self.failedLookups = failedLookups
        self.gate = gate
    }

    func beforeCommit() async throws {
        await gate.pass()
        guard refusals > 0 else { return }
        refusals -= 1
        throw StoreIssue.storageUnavailable
    }

    func beforeLookup() throws {
        guard failedLookups > 0 else { return }
        failedLookups -= 1
        throw StoreIssue.storageUnavailable
    }

    func answer(_ result: ManagedRegistrationAcknowledgement) -> ManagedRegistrationAcknowledgement {
        guard result.state == .registered, reviews > 0 else { return result }
        reviews -= 1
        return ManagedRegistrationAcknowledgement(operationID: result.operationID, attemptID: result.attemptID, state: result.state,
                                                  recordingID: result.recordingID, copyID: result.copyID, requiresReview: true)
    }
}

/// The real registration with `RegistrationFaults`.
struct FaultyRegistration: ManagedDownloadPolicy, ManagedDownloadResourceReleasing {
    let base: DownloadRegistrationPolicy
    let faults: RegistrationFaults

    static func storage(_ faults: RegistrationFaults) -> DownloadStorage {
        DownloadStorage(policy: { FaultyRegistration(base: $0, faults: faults) })
    }

    func begin(_ context: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(context) }
    func validateRequest(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit) async throws {
        try await base.validateRequest(context, permit: permit)
    }
    func prepare(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                 material: DownloadPreparedPublication) async throws -> ManagedPublicationPlan {
        try await base.prepare(context, permit: permit, material: material)
    }
    func validatePublication(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan) async throws {
        try await base.validatePublication(context, permit: permit, plan: plan)
    }
    func commit(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit, plan: ManagedPublicationPlan,
                copy: LocalCopy) async throws -> ManagedRegistrationAcknowledgement {
        try await faults.beforeCommit()
        let result = try await base.commit(context, permit: permit, plan: plan, copy: copy)
        return await faults.answer(result)
    }
    func lookup(_ context: ManagedDownloadContext, permit: ManagedDownloadPermit,
                plan: ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement {
        try await faults.beforeLookup()
        let result = try await base.lookup(context, permit: permit, plan: plan)
        return await faults.answer(result)
    }
    func releaseResources(_ context: ManagedDownloadContext) async { await base.releaseResources(context) }
}
