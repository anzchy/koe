import Foundation
import Testing
import KoeProtocol
import KoeTransport
import KoeDownload
@_spi(CardAccess) import KoeSession
@testable import KoeProbeCore

// Time is virtual: a whole window adds 3 s, an early end 0.25 s and a connection 0.5 s.
private actor ComparisonClock: DownloadClock {
    private var value = Duration.zero
    func advance(_ step: Duration) { value += step }
    func elapsed() -> Duration { value }
    func sleep(until deadline: Duration) throws { throw CancellationError() }
}
private actor ComparisonGate {
    private(set) var reached = false
    private var cancelled = false
    private var waiting: CheckedContinuation<Void, any Error>?
    func wait() async throws {
        reached = true
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if cancelled { continuation.resume(throwing: CancellationError()) } else { waiting = continuation }
            }
        } onCancel: { Task { await self.cancel() } }
    }
    func open() { let pending = waiting; waiting = nil; pending?.resume() }
    private func cancel() {
        cancelled = true
        let pending = waiting; waiting = nil; pending?.resume(throwing: CancellationError())
    }
    // Ends with the suite's time limit, which cancels the test.
    func untilReached() async throws {
        while !reached { try Task.checkCancellation(); await Task.yield() }
    }
}

private struct CardRow: Sendable {
    var name: String
    var time = "20260203040506"
    var bytes = 987654
}
private func rows(_ count: Int) -> [CardRow] {
    guard count > 0 else { return [] }
    return (1...count).map { CardRow(name: "synthetic-\($0)") }
}
private func countFrame(_ count: Int) throws -> Data {
    let low: [UInt8] = (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) }
    let rest: [UInt8] = [1, 0, 0, 0, 7, 8, 9, 10]
    return try Frame(command: 0x42, body: Data(low + rest)).encoded()
}
private func pageFrame(_ rows: [CardRow], _ range: ClosedRange<Int>) throws -> Data {
    var text = ""
    for number in range where number <= rows.count {
        let row = rows[number - 1]
        text += "\(number),\(row.name),\(row.time),\(row.bytes);"
    }
    return try Frame(command: 0x43, body: Data(text.utf8)).encoded()
}
// What the card sends for request `number`, counted from 1 over both reads. With eight
// recordings each read has five requests, so the second read starts at number 6.
private typealias CardScript = @Sendable (_ number: Int, _ page: ClosedRange<Int>?) throws -> [Data]
private func steady(_ rows: [CardRow]) -> CardScript {
    { _, page in
        if let page { return [try pageFrame(rows, page)] }
        return [try countFrame(rows.count)]
    }
}
// The last one ends as many requests early as the new rule expects, but the wrong ones: with
// eight recordings, the first of the second read waits and the last of it does not.
private enum WindowHabit: Sendable { case obeysCheck, neverEndsEarly, alwaysEndsEarly, endsTheWrongOnes }

private actor ComparisonCard {
    let clock = ComparisonClock()
    let gate = ComparisonGate()
    private let script: CardScript
    private let heldRequest: Int?
    private(set) var commands: [UInt16] = []
    private(set) var early: [Bool] = []
    init(_ script: @escaping CardScript, heldRequest: Int? = nil) { self.script = script; self.heldRequest = heldRequest }
    func answer(_ command: UInt16, _ page: ClosedRange<Int>?) async throws -> [Data] {
        commands.append(command)
        let number = commands.count
        if number == heldRequest { try await gate.wait() }
        return try script(number, page)
    }
    func ended(early value: Bool) async {
        early.append(value)
        await clock.advance(value ? .milliseconds(250) : .seconds(3))
    }
}
private actor ComparisonPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    private let card: ComparisonCard
    private let habit: WindowHabit
    private var blocks: [Data]
    private var used = false
    private let notice = AsyncStream<BluetoothNotice>.makeStream()
    init(generation: UUID, card: ComparisonCard, habit: WindowHabit, serial: String) throws {
        self.generation = generation; self.card = card; self.habit = habit
        let text = Data(serial.utf8)
        let information = Data([0x81, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5, 3, 0, 0, 0])
        let identity = Data([0x82]) + text + Data(repeating: 0, count: 15 - text.count)
        let challenge = Data([0xc2, 1, 0]) + Data(0..<12) + Data([0])
        let completion = Data([0xc3, 1, 0, 1]) + Data(repeating: 0, count: 12)
        let plain: [Data] = [information, identity, challenge, completion]
        blocks = try plain.map { try SessionBlockCipher.encrypt($0, key: Data(repeating: 0x22, count: 16)) }
    }
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .sent }
    func readAuthentication() throws -> BluetoothPacket {
        guard !blocks.isEmpty else { throw BluetoothFailure.invalidAuthentication }
        return BluetoothPacket(generation: generation, bytes: blocks.removeFirst())
    }
    func readOnlyWindow(command: UInt16, body: Data) async throws -> [Data] {
        try await readOnlyWindow(command: command, body: body, until: nil).replies
    }
    func readOnlyWindow(command: UInt16, body: Data, until isComplete: BluetoothWindowCheck?) async throws -> BluetoothWindowReply {
        guard blocks.isEmpty, !used else { throw BluetoothFailure.busy }
        used = true
        var window = try BluetoothReadWindow(generation: generation, command: command, body: body)
        let bytes = Array(body)
        let page: ClosedRange<Int>? = command == 0x43 ? Self.word(bytes, 0)...Self.word(bytes, 4) : nil
        var replies: [Data] = []
        let answers = try await card.answer(command, page), number = await card.commands.count
        let wrong = habit == .endsTheWrongOnes ? number : 0
        for frame in answers {
            try window.append(BluetoothPacket(generation: generation, bytes: frame))
            replies.append(frame)
            let accepted = isComplete?(replies) ?? (wrong == 10)
            if isComplete == nil, !accepted { continue }
            if habit == .alwaysEndsEarly || (accepted && habit != .neverEndsEarly && wrong != 6) {
                await card.ended(early: true)
                return BluetoothWindowReply(replies: replies, endedEarly: true)
            }
        }
        await card.ended(early: false)
        return BluetoothWindowReply(replies: try window.finish(windowEnded: true), endedEarly: false)
    }
    private static func word(_ bytes: [UInt8], _ start: Int) -> Int {
        var value = 0
        for offset in 0..<4 { value |= Int(bytes[start + offset]) << (offset * 8) }
        return value
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func loseLink() { notice.continuation.yield(.disconnected) }
    func close() { notice.continuation.yield(.disconnected); notice.continuation.finish() }
}
private actor ComparisonRadio: BluetoothRadio {
    let card: ComparisonCard
    private let habit: WindowHabit
    private let swappedAfter: Int?
    private var opened: [ComparisonPhysical] = []
    private let advertisement = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5]))
    init(_ card: ComparisonCard, habit: WindowHabit = .obeysCheck, swappedAfter: Int? = nil) {
        self.card = card; self.habit = habit; self.swappedAfter = swappedAfter
    }
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, advertisement))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        await card.clock.advance(.milliseconds(500))
        let swapped = swappedAfter.map { opened.count >= $0 } ?? false
        let value = try ComparisonPhysical(generation: generation, card: card, habit: habit, serial: swapped ? "SYNTHETIC-02" : "SYNTHETIC-01")
        opened.append(value)
        return value
    }
    func last() -> ComparisonPhysical? { opened.last }
}
private let deviceInput = String(repeating: "11", count: 16)
private let transportInput = String(repeating: "22", count: 16)

private func connected(_ radio: ComparisonRadio) async throws -> ProbeRuntime {
    let runtime = try ProbeRuntime(radio: radio, clock: radio.card.clock)
    let cards = try await runtime.discover()
    let card = try #require(cards.first)
    try await runtime.connect(card.id, device: deviceInput, transport: transportInput)
    return runtime
}
private func compare(_ card: ComparisonCard, habit: WindowHabit = .obeysCheck, swappedAfter: Int? = nil) async throws -> ProbeListComparison {
    let runtime = try await connected(ComparisonRadio(card, habit: habit, swappedAfter: swappedAfter))
    let value = try await runtime.compareListing { _ in }
    await runtime.disconnect()
    return value
}
private actor ProgressLog {
    private(set) var values: [ProbeListProgress] = []
    func add(_ value: ProbeListProgress) { values.append(value) }
}

@Suite(.timeLimit(.minutes(1))) struct ProbeListCompareTests {
    @Test func firstReadWaitsForEveryWindowAndTheSecondEndsEarly() async throws {
        let card = ComparisonCard(steady(rows(8))), log = ProgressLog()
        let runtime = try await connected(ComparisonRadio(card))
        let value = try await runtime.compareListing { await log.add($0) }
        #expect(value.outcome == .identical)
        let endings = await card.early
        #expect(endings == [false, false, false, false, false, true, true, true, true, false])
        #expect(value.full?.count == 8)
        #expect(value.early?.count == 8)
        #expect(value.full?.elapsed == .milliseconds(17500)) // five connections and five whole windows
        #expect(value.early?.elapsed == .milliseconds(6500))
        #expect(value.full?.lateFrames == 0)
        let progress = await log.values
        #expect(progress.map(\.finished) == [1, 2, 3, 4, 5, 1, 2, 3, 4, 5])
        #expect(progress.allSatisfy { $0.total == 5 })
        // The old rule ends with the comparison.
        #expect(try await runtime.refresh().isDownloadReady)
        #expect(await card.early.suffix(5) == [true, true, true, true, false])
        let commands = await card.commands
        #expect(Set(commands) == [0x42, 0x43])
        await runtime.disconnect()
    }

    @Test func emptyCardIsCompared() async throws {
        let value = try await compare(ComparisonCard(steady([])))
        #expect(value.outcome == .identical)
        #expect(value.full?.requests == 2)
        #expect(value.early?.requests == 2)
    }

    @Test func framesAfterACompleteReplyAreCountedInTheFirstRead() async throws {
        let plain = steady(rows(8))
        // A count, a page and the last count of each read are sent twice.
        let value = try await compare(ComparisonCard({ number, page in
            let frames = try plain(number, page)
            return [1, 2, 5, 6, 7, 10].contains(number) ? frames + frames : frames
        }))
        #expect(value.outcome == .identical)
        #expect(value.full?.lateFrames == 2) // the last count has no early end to compare with
        #expect(value.reportText.contains("收齐之后又到 2 帧"))
        #expect(!value.mayGoOn)
        for text in [value.headline, value.nextStep] { #expect(text.contains("不要下载")) }
        #expect(value.reportText.contains("记入 #90"))
    }

    // A page is complete with its second frame here, so only the third one is late.
    @Test func framesThatCompleteAPageAreNotLate() async throws {
        let all = rows(8)
        let value = try await compare(ComparisonCard({ number, page in
            guard let page else { return [try countFrame(8)] }
            if number != 2 { return [try pageFrame(all, page)] }
            let second = try pageFrame(all, 4...5)
            return [try pageFrame(all, 1...3), second, second]
        }))
        #expect(value.outcome == .identical)
        #expect(value.full?.lateFrames == 1)
    }

    @Test func changedSizeInTheSecondReadIsADifference() async throws {
        let before = steady(rows(8))
        var changed = rows(8); changed[6].bytes += 1
        let after = steady(changed)
        let value = try await compare(ComparisonCard({ number, page in try number < 6 ? before(number, page) : after(number, page) }))
        #expect(value.outcome == .different(ProbeListDifferences(totals: false, onlyFull: 0, onlyEarly: 0, times: 0, sizes: 1, order: 0)))
    }

    private func grant(_ list: ListSnapshot) throws -> ProbeNativeDownloadAuthorization {
        try ProbeNativeDownloadAuthorization(snapshot: list, targets: [list.entries[0]],
            outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
    }
    // Whatever the conclusion, neither a list of the comparison nor an earlier one may be used.
    @Test(arguments: [0, 1, 2]) func noListOutlivesAComparison(ending: Int) async throws {
        let plain = steady(rows(8)), more = steady(rows(9))
        // Requests 1 to 5 are the earlier list, 6 to 10 the first read, 11 to 15 the second.
        let card = ComparisonCard({ number, page in
            if ending == 1, number > 10 { return try more(number, page) }
            if ending == 2, number == 12 { return [] }
            return try plain(number, page)
        })
        let runtime = try await connected(ComparisonRadio(card))
        let before = try await runtime.refresh().snapshot
        let value = try await runtime.compareListing { _ in }
        switch ending {
        case 0: #expect(value.outcome == .identical)
        case 1: #expect(value.outcome == .different(ProbeListDifferences(totals: true, onlyFull: 0, onlyEarly: 1, times: 0, sizes: 0, order: 0)))
        default: #expect(value.outcome == .incomplete(.readFailed))
        }
        #expect(await runtime.listing.currentResult() == nil)
        let refused = try grant(before)
        await #expect(throws: (any Error).self) { _ = try await runtime.makeNativeDownloadSource(refused) }
        if ending == 0 { // a new read is accepted again
            _ = try await runtime.makeNativeDownloadSource(try grant(try await runtime.refresh().snapshot))
        }
        await runtime.disconnect()
    }

    @Test func lateContradictionStopsBeforeTheSecondRead() async throws {
        let plain = steady(rows(8))
        let card = ComparisonCard({ number, page in
            var frames = try plain(number, page)
            if number == 2 { frames.append(try pageFrame([CardRow(name: "synthetic-1", bytes: 5)], 1...1)) }
            return frames
        })
        let value = try await compare(card)
        #expect(value.outcome == .incomplete(.readFailed))
        #expect(value.full?.lateFrames == 1)
        #expect(value.early == nil)
        #expect(await card.commands.count == 2)
    }

    @Test func recordingAddedBetweenTheReadsIsADifference() async throws {
        let before = steady(rows(8)), after = steady(rows(9))
        let value = try await compare(ComparisonCard({ number, page in try number < 6 ? before(number, page) : after(number, page) }))
        #expect(value.outcome == .different(ProbeListDifferences(totals: true, onlyFull: 0, onlyEarly: 1, times: 0, sizes: 0, order: 0)))
        #expect(value.headline.contains("不要下载"))
        #expect(value.reportText.contains("总数：旧规则 8 条，新规则 9 条"))
        #expect(value.reportText.contains("新录音"))
    }

    @Test func countChangedDuringOneReadIsNotComplete() async throws {
        let before = steady(rows(8)), after = steady(rows(9))
        let value = try await compare(ComparisonCard({ number, page in try number < 3 ? before(number, page) : after(number, page) }))
        #expect(value.outcome == .incomplete(.listChanged))
    }

    @Test func failedSecondReadIsNotComplete() async throws {
        let plain = steady(rows(8))
        let value = try await compare(ComparisonCard({ number, page in try number == 7 ? [] : plain(number, page) }))
        #expect(value.outcome == .incomplete(.readFailed))
        #expect(value.full?.count == 8)
        #expect(value.headline.contains("没有完成"))
        #expect(!value.reportText.contains("结论：一致"))
    }

    // The first connection and five requests use six connections.
    @Test func anotherCardInTheSecondReadIsNotComplete() async throws {
        let value = try await compare(ComparisonCard(steady(rows(8))), swappedAfter: 6)
        #expect(value.outcome == .incomplete(.sessionEnded))
    }

    @Test func readThatDidNotFollowItsRuleIsNotComplete() async throws {
        let waiting = try await compare(ComparisonCard(steady(rows(8))), habit: .neverEndsEarly)
        #expect(waiting.outcome == .incomplete(.ruleNotFollowed))
        #expect(waiting.early != nil)
        let hasty = try await compare(ComparisonCard(steady(rows(8))), habit: .alwaysEndsEarly)
        #expect(hasty.outcome == .incomplete(.ruleNotFollowed))
        #expect(hasty.early == nil)
        let misplaced = try await compare(ComparisonCard(steady(rows(8))), habit: .endsTheWrongOnes)
        #expect(misplaced.outcome == .incomplete(.ruleNotFollowed))
        #expect(misplaced.early != nil)
    }

    @Test func nothingElseStartsDuringAComparison() async throws {
        let card = ComparisonCard(steady(rows(8)), heldRequest: 7), runtime = try await connected(ComparisonRadio(card))
        let list = try await runtime.refresh().snapshot // requests 1 to 5
        let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: [list.entries[0]],
            outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
        let work = Task { try await runtime.compareListing { _ in } }
        try await card.gate.untilReached()
        await #expect(throws: ProbeNativeDownloadFailure.busy) { _ = try await runtime.runNativeBatch(grant) { _ in } }
        await #expect(throws: ProbeNativeDownloadFailure.busy) { _ = try await runtime.makeNativeDownloadSource(grant) }
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.compareListing { _ in } }
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.refresh() }
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.snapshot() }
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.discover() }
        await #expect(throws: ConnectionIssue.busy) { try await runtime.connect(UUID(), device: deviceInput, transport: transportInput) }
        #expect(await card.commands.count == 7)
        work.cancel()
        #expect(try await work.value.outcome == .incomplete(.cancelled))
        await runtime.disconnect()
    }

    @Test func comparisonDoesNotStartUnderADownloadAuthorization() async throws {
        let card = ComparisonCard(steady(rows(8))), runtime = try await connected(ComparisonRadio(card))
        let list = try await runtime.refresh().snapshot
        let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: [list.entries[0]],
            outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
        _ = try await runtime.makeNativeDownloadSource(grant)
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.compareListing { _ in } }
        #expect(await card.commands.count == 5)
        await runtime.disconnect()
    }

    // KoeKit has made the grant, but the runtime has not taken note of it yet.
    @Test func comparisonDoesNotStartWhileADownloadIsBeingAuthorized() async throws {
        let card = ComparisonCard(steady(rows(8))), runtime = try await connected(ComparisonRadio(card)), gate = ComparisonGate()
        let list = try await runtime.refresh().snapshot
        let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: [list.entries[0]],
            outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
        await runtime.setNativeSourceMadeForTesting { try? await gate.wait() }
        let work = Task { _ = try await runtime.makeNativeDownloadSource(grant) }
        try await gate.untilReached()
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.compareListing { _ in } }
        await #expect(throws: ProbeNativeDownloadFailure.busy) { _ = try await runtime.makeNativeDownloadSource(grant) }
        #expect(await card.commands.count == 5)
        await gate.open()
        try await work.value
        await #expect(throws: ConnectionIssue.busy) { _ = try await runtime.compareListing { _ in } }
        #expect(await card.commands.count == 5)
        await runtime.disconnect()
    }

    @Test func refusedAuthorizationDoesNotBlockAComparison() async throws {
        let card = ComparisonCard(steady(rows(8))), runtime = try await connected(ComparisonRadio(card))
        let list = try await runtime.refresh().snapshot
        let grant = try ProbeNativeDownloadAuthorization(snapshot: list, targets: [list.entries[0]],
            outputDirectory: FileManager.default.temporaryDirectory, confirmedTargets: true, confirmedOutput: true)
        await runtime.listing.invalidate()
        await #expect(throws: ProbeNativeDownloadFailure.incompleteList) { _ = try await runtime.makeNativeDownloadSource(grant) }
        #expect(try await runtime.compareListing { _ in }.outcome == .identical)
        await runtime.disconnect()
    }
}

private func list(_ rows: [CardRow]) -> ListSnapshot {
    let firmware = FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5")
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-01"), firmware: firmware)
    var entries: [RecordingEntry] = []
    for (offset, row) in rows.enumerated() {
        entries.append(RecordingEntry(index: String(offset + 1), originalName: row.name, recordedTime: row.time, byteCount: UInt64(row.bytes)))
    }
    return ListSnapshot(session: session, independentCount: rows.count, entries: entries, coveredRanges: [], completeness: .complete)
}

@Suite struct ProbeListDifferenceTests {
    @Test func eachFieldIsReportedByItself() {
        let base = rows(3)
        var name = base, time = base, size = base, order = base
        name[1].name = "synthetic-other"
        time[1].time = "20260203040507"
        size[1].bytes += 1
        order.swapAt(0, 1)
        let cases: [([CardRow], ProbeListDifferences)] = [
            (name, ProbeListDifferences(totals: false, onlyFull: 1, onlyEarly: 1, times: 0, sizes: 0, order: 0)),
            (time, ProbeListDifferences(totals: false, onlyFull: 0, onlyEarly: 0, times: 1, sizes: 0, order: 0)),
            (size, ProbeListDifferences(totals: false, onlyFull: 0, onlyEarly: 0, times: 0, sizes: 1, order: 0)),
            (order, ProbeListDifferences(totals: false, onlyFull: 0, onlyEarly: 0, times: 0, sizes: 0, order: 2)),
            // A missing first recording is not also an order difference of the others.
            (Array(base.dropFirst()), ProbeListDifferences(totals: true, onlyFull: 1, onlyEarly: 0, times: 0, sizes: 0, order: 0))
        ]
        for (changed, expected) in cases {
            #expect(ProbeListComparison.outcome(full: list(base), early: list(changed)) == .different(expected))
        }
        #expect(ProbeListComparison.outcome(full: list(base), early: list(base)) == .identical)
    }

    @Test func reportHoldsNoNameTimeSizeOrSerial() {
        var changed = rows(3)
        changed[0].name = "synthetic-other"; changed[1].time = "20260203040507"; changed[2].bytes = 123456
        let outcome = ProbeListComparison.outcome(full: list(rows(3)), early: list(changed))
        let report = ProbeListComparison(outcome: outcome, full: nil, early: nil).reportText
        for secret in ["synthetic", "SYNTHETIC", "20260203", "987654", "123456"] { #expect(!report.contains(secret)) }
        for field in ["文件名：", "录制时间：1 条不同", "大小：1 条不同"] { #expect(report.contains(field)) }
    }

    // Two reads that both waited would agree without having compared the two rules.
    @Test func everyRequestButTheLastMustBeAllowedToEndEarly() {
        var numbers = ProbeListPassNumbers()
        numbers.requests = 5; numbers.mayEndEarly = 4
        #expect(numbers.followedRule(count: 8))
        numbers.mayEndEarly = 0
        #expect(!numbers.followedRule(count: 8))
        numbers.mayEndEarly = 4; numbers.lastMayEndEarly = true
        #expect(!numbers.followedRule(count: 8))
    }

    @Test func expectedTimeIsStatedForALargeCard() {
        #expect(ProbeListComparison.requests(for: 1000) == 401)
        #expect(ProbeListComparison.planText.contains("1000 条约 20 分钟"))
        let progress = ProbeListProgress(rule: .fullWindows, finished: 1, total: 401, elapsed: .seconds(4))
        #expect(progress.text.contains("1/401"))
        #expect(progress.text.contains("还需约 27 分钟"))
        let last = ProbeListProgress(rule: .fullWindows, finished: 401, total: 401, elapsed: .seconds(1604))
        #expect(last.text.contains("401/401"))
        #expect(!last.text.contains("还需"))
    }
}

@MainActor private func readyModel(_ radio: ComparisonRadio) async throws -> ProbeModel {
    let model = ProbeModel(runtime: try ProbeRuntime(radio: radio, clock: radio.card.clock))
    model.confirmed = true
    await model.observe()
    model.scan(); await model.waitForOperation()
    model.deviceKey = deviceInput; model.transportKey = transportInput
    model.connect(); await model.waitForOperation()
    while !model.ready { try Task.checkCancellation(); await Task.yield() }
    return model
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct ProbeListCompareModelTests {
    @Test func finishedComparisonIsShownButGivesNothingToDownload() async throws {
        let model = try await readyModel(ComparisonRadio(ComparisonCard(steady(rows(8)))))
        #expect(model.canCompare && model.comparison == nil)
        model.compare()
        #expect(model.busy && !model.canCompare)
        await model.waitForOperation()
        #expect(model.comparison?.outcome == .identical)
        #expect(model.comparisonProgress == nil)
        #expect(!model.busy && model.ready)
        #expect(model.download.available == nil)
        await model.cancel()
        #expect(model.comparison?.outcome == .identical) // still there to copy
        model.scan()
        #expect(model.comparison == nil) // the next card starts without it
        await model.waitForOperation()
        await model.cancel()
    }

    // Every ending but an identical list without late frames says so in the status line too.
    @Test func statusLeadsOnOnlyAfterACleanComparison() async throws {
        let plain = steady(rows(8)), more = steady(rows(9))
        let cards: [(CardScript, String)] = [
            (plain, "如需下载"),
            ({ number, page in try number == 2 ? plain(number, page) + plain(number, page) : plain(number, page) }, "先不要下载"),
            ({ number, page in try number < 6 ? plain(number, page) : more(number, page) }, "不要下载"),
            ({ number, page in try number < 3 ? plain(number, page) : more(number, page) }, "没有完成。不要下载"),
            // The session itself ends here; the status line then names that cause.
            ({ number, page in try number == 7 ? [] : plain(number, page) }, "已停止")
        ]
        for (index, (script, text)) in cards.enumerated() {
            let model = try await readyModel(ComparisonRadio(ComparisonCard(script)))
            model.compare()
            await model.waitForOperation()
            // The end of the session arrives on its own way, maybe after the result.
            if index == cards.count - 1 { while model.ready { try Task.checkCancellation(); await Task.yield() } }
            #expect(model.comparison?.mayGoOn == (index == 0))
            #expect(model.status.contains(text))
            #expect(model.status.contains("如需下载") == (index == 0))
            await model.cancel()
        }
    }

    @Test func cancelledComparisonIsNotCompleteAndBlocksOtherReadsUntilThen() async throws {
        let card = ComparisonCard(steady(rows(8)), heldRequest: 7), model = try await readyModel(ComparisonRadio(card))
        model.compare()
        try await card.gate.untilReached()
        model.list(); model.scan(); model.compare(); model.download.start()
        #expect(model.busy && !model.download.canStart && !model.download.active)
        #expect(await card.commands.count == 7)
        await model.cancel()
        #expect(model.comparison?.outcome == .incomplete(.cancelled))
        #expect(model.comparison?.stoppedAfter?.rule == .earlyEnd)
        #expect(model.comparison?.stoppedAfter?.finished == 1)
        #expect(model.comparisonProgress == nil)
        #expect(!model.busy && !model.ready)
        #expect(await card.commands.count == 7)
    }

    @Test func lostConnectionIsNotComplete() async throws {
        let card = ComparisonCard(steady(rows(8)), heldRequest: 7), radio = ComparisonRadio(card)
        let model = try await readyModel(radio)
        model.compare()
        try await card.gate.untilReached()
        await radio.last()?.loseLink()
        while model.ready { try Task.checkCancellation(); await Task.yield() }
        #expect(model.comparison?.outcome == .incomplete(.sessionEnded))
        await model.waitForOperation()
        #expect(model.comparison?.outcome == .incomplete(.sessionEnded))
        #expect(!model.busy && !model.canCompare)
        await model.cancel()
    }
}
