import Foundation
import Testing
import KoeProtocol
@testable import KoeTransport
@_spi(CardAccess) import KoeSession
import KoeDownload

// Time in this file is virtual. `driveWindow` calls the production window reader in the
// order in which the driver's serial queue would; nothing waits and no radio is used.
private struct Arrival: Sendable {
    let at: Double
    let bytes: Data
    init(_ at: Double, _ bytes: Data) { self.at = at; self.bytes = bytes }
}
private func driveWindow(_ reader: BluetoothWindowReader, generation: UUID, _ arrivals: [Arrival]) -> (endedAt: Double, broken: Bool) {
    var endedAt: Double?
    for arrival in arrivals where arrival.at < BluetoothWindowReader.limitSeconds {
        do { try reader.append(BluetoothPacket(generation: generation, bytes: arrival.bytes)) }
        catch { // the driver retires the connection with this error
            reader.pending.failOperations(error)
            return (endedAt ?? arrival.at, true)
        }
        if endedAt == nil, reader.pending.window == nil { endedAt = arrival.at }
        // Later arrivals still reach the reader: the driver delivers them until the
        // caller has closed the connection.
    }
    let waiting = reader.pending.window != nil
    do { try reader.expire() } catch { return (BluetoothWindowReader.limitSeconds, true) }
    return (waiting ? BluetoothWindowReader.limitSeconds : endedAt ?? 0, false)
}
private typealias WindowResult = Result<BluetoothWindowReply, any Error>

// Always settles: a rule that no longer ends the window fails an expectation, not the run.
private func openWindow(_ command: UInt16 = 0x42, body: Data = Data(), until isComplete: BluetoothWindowCheck?,
                        _ steps: (BluetoothWindowReader, UUID) -> Void) async -> WindowResult {
    let generation = UUID()
    let reader = BluetoothWindowReader(generation: generation)
    do {
        return .success(try await withCheckedThrowingContinuation { continuation in
            do { try reader.begin(command: command, body: body, until: isComplete, reply: continuation) }
            catch { continuation.resume(throwing: error); return }
            steps(reader, generation)
            try? reader.expire()
        })
    } catch { return .failure(error) }
}

private actor WindowLog {
    private(set) var endedAt: [Double] = []
    func add(_ value: Double) { endedAt.append(value) }
}
// The real listing adapter above the real window reader.
private func timedAdapter(_ log: WindowLog, early: Bool, _ arrivals: [Arrival]) -> BluetoothListingAdapter {
    BluetoothListingAdapter { _, command, body, isComplete in
        var endedAt = 0.0
        let result = await openWindow(command, body: body, until: early ? isComplete : nil) { reader, generation in
            endedAt = driveWindow(reader, generation: generation, arrivals).endedAt
        }
        await log.add(endedAt)
        return try result.get().replies
    }
}
private func countFrame(_ count: Int, free: UInt8 = 1) throws -> Data {
    let low = (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) }
    return try Frame(command: 0x42, body: Data(low + [free, 0, 0, 0, 7, 8, 9, 10])).encoded()
}
private func rowFrame(_ text: String) throws -> Data { try Frame(command: 0x43, body: Data(text.utf8)).encoded() }
private func entries(_ range: ClosedRange<Int>) throws -> [RecordingEntry] {
    try ListResponse.decodeWindow(notifications: [listingFrame(range)], range: range)
}
// Like every request of a list read except its last count.
private func earlyRequest() -> ListingRequest { ListingRequest(session: listingSession(), mayEndEarly: true) }
private func lastPage(previous: [RecordingEntry]?) -> ListingWindowRequest {
    ListingWindowRequest(binding: earlyRequest(), range: 6...8, previous: previous)
}

enum UnsettledWindow: CaseIterable, Sendable {
    case countMissing, countWrongLength, countsContradictInOneNotification, freeSpaceContradicts
    case countFollowedByErrorFrame, countFollowedByHalfFrame, countDamaged
    case rowMissing, onlyRepeatedRows, halfPage, pageDamaged, tooManyRows, rowContradictsEarlierPage
    case pageFollowedByErrorFrame, pageFollowedByHalfFrame, rowUnreadable

    var isCount: Bool {
        switch self {
        case .countMissing, .countWrongLength, .countsContradictInOneNotification, .freeSpaceContradicts,
             .countFollowedByErrorFrame, .countFollowedByHalfFrame, .countDamaged: true
        default: false
        }
    }
    // Content the transport itself rejects already ended the window at once before #90.
    var endsAt: Double {
        switch self {
        case .countFollowedByErrorFrame, .countDamaged, .pageDamaged, .pageFollowedByErrorFrame: 0.25
        default: 3
        }
    }
    var failure: String {
        switch self {
        case .countMissing: "timeout"
        case .countWrongLength: "invalidReply"
        case .countsContradictInOneNotification, .freeSpaceContradicts: "countChanged"
        case .countFollowedByErrorFrame, .pageFollowedByErrorFrame: "unexpectedResponse"
        case .countFollowedByHalfFrame, .halfPage, .pageFollowedByHalfFrame: "truncated"
        case .countDamaged, .pageDamaged: "badCRC"
        case .rowMissing, .onlyRepeatedRows: "incompleteList"
        case .tooManyRows, .rowContradictsEarlierPage, .rowUnreadable: "invalidList"
        }
    }
    fileprivate func arrivals() throws -> [Arrival] {
        let count = try countFrame(8), page = try listingFrame(6...8)
        let error = try Frame(command: 0x0543).encoded()
        func damaged(_ bytes: Data) -> Data { var copy = bytes; copy[9] ^= 1; return copy }
        switch self {
        case .countMissing: return []
        case .countWrongLength: return [Arrival(0.25, try Frame(command: 0x42, body: Data(repeating: 0, count: 8)).encoded())]
        case .countsContradictInOneNotification: return [Arrival(0.25, count + (try countFrame(9)))]
        case .freeSpaceContradicts: return [Arrival(0.25, count + (try countFrame(8, free: 2)))]
        case .countFollowedByErrorFrame: return [Arrival(0.25, count + error)]
        case .countFollowedByHalfFrame: return [Arrival(0.25, count + count.prefix(6))]
        case .countDamaged: return [Arrival(0.25, damaged(count))]
        case .rowMissing: return [Arrival(0.25, try listingFrame(6...7))]
        case .onlyRepeatedRows: return [Arrival(0.25, try listingFrame(1...5))]
        case .halfPage: return [Arrival(0.25, page.dropLast(3))]
        case .pageDamaged: return [Arrival(0.25, damaged(page))]
        case .tooManyRows: return [Arrival(0.25, try listingFrame(6...9))]
        case .rowContradictsEarlierPage: return [Arrival(0.25, page + (try rowFrame("1,synthetic-1,20260101000000,74;")))]
        case .pageFollowedByErrorFrame: return [Arrival(0.25, page + error)]
        case .pageFollowedByHalfFrame: return [Arrival(0.25, page + error.prefix(6))]
        case .rowUnreadable: return [Arrival(0.25, page + (try rowFrame("9,unreadable;")))]
        }
    }
}

@Suite struct ListingEarlyEndTests {
    @Test func completeCountEndsAtItsArrival() async throws {
        let log = WindowLog(), request = earlyRequest()
        let reply = try await timedAdapter(log, early: true, [Arrival(0.25, try countFrame(8))]).independentCount(request)
        #expect(reply.count == 8)
        #expect(await log.endedAt == [0.25])
    }

    @Test func splitCountEndsWithItsLastByte() async throws {
        let log = WindowLog(), request = earlyRequest(), frame = try countFrame(8)
        let arrivals = [Arrival(0.25, frame.prefix(7)), Arrival(0.5, Data(frame.dropFirst(7).dropLast())), Arrival(0.75, frame.suffix(1))]
        #expect(try await timedAdapter(log, early: true, arrivals).independentCount(request).count == 8)
        #expect(await log.endedAt == [0.75])
    }

    @Test func pageEndsOnlyWhenTheLastNewRowArrivesAfterRepeatedRows() async throws {
        let log = WindowLog(), last = try listingFrame(8...8)
        let arrivals = [Arrival(0.25, try listingFrame(1...5)), Arrival(0.5, try listingFrame(6...7)),
                        Arrival(0.75, last.prefix(10)), Arrival(1, Data(last.dropFirst(10)))]
        let request = lastPage(previous: try entries(1...5))
        let reply = try await timedAdapter(log, early: true, arrivals).window(request)
        let page = try ListResponse.decodeWindow(notifications: reply.notifications, range: 6...8, previous: entries(1...5))
        #expect(page.map(\.originalName) == ["synthetic-6", "synthetic-7", "synthetic-8"])
        #expect(await log.endedAt == [1])
    }

    // Both runs use the same arrivals; the second has no completeness check, as before #90.
    @Test(arguments: UnsettledWindow.allCases)
    func unsettledWindowKeepsItsPreviousResultAndTime(_ window: UnsettledWindow) async throws {
        let arrivals = try window.arrivals(), previous = try entries(1...5)
        for early in [true, false] {
            let log = WindowLog(), adapter = timedAdapter(log, early: early, arrivals)
            var failure = "none"
            do {
                if window.isCount { _ = try await adapter.independentCount(earlyRequest()) }
                else {
                    let reply = try await adapter.window(lastPage(previous: previous))
                    _ = try ListResponse.decodeWindow(notifications: reply.notifications, range: 6...8, previous: previous)
                }
            } catch { failure = String(describing: error) }
            #expect(failure == window.failure, "early: \(early)")
            #expect(await log.endedAt == [window.endsAt], "early: \(early)")
        }
    }

    @Test func halfPushDelaysTheEndUntilThePushIsWhole() async throws {
        let log = WindowLog(), push = try Frame(command: 0x0140, body: Data([1, 2, 3])).encoded()
        let arrivals = [Arrival(0.25, try countFrame(8) + push.prefix(5)), Arrival(0.5, Data(push.dropFirst(5)))]
        #expect(try await timedAdapter(log, early: true, arrivals).independentCount(earlyRequest()).count == 8)
        #expect(await log.endedAt == [0.5])
    }

    // Three repeated rows look like three new ones to a caller that did not say what it has.
    @Test func pageWithoutKnownEarlierRowsWaitsForTheWholeWindow() async throws {
        let log = WindowLog(), arrivals = [Arrival(0.25, try listingFrame(1...3)), Arrival(0.5, try listingFrame(6...8))]
        let reply = try await timedAdapter(log, early: true, arrivals).window(lastPage(previous: nil))
        #expect(reply.notifications.count == 2)
        #expect(await log.endedAt == [3])
    }

    @Test func requestWithoutPermissionWaitsForTheWholeWindow() async throws {
        let count = WindowLog(), page = WindowLog(), plain = ListingRequest(session: listingSession())
        #expect(try await timedAdapter(count, early: true, [Arrival(0.25, try countFrame(8))]).independentCount(plain).count == 8)
        #expect(await count.endedAt == [3])
        let request = ListingWindowRequest(binding: plain, range: 6...8, previous: try entries(1...5))
        _ = try await timedAdapter(page, early: true, [Arrival(0.25, try listingFrame(6...8))]).window(request)
        #expect(await page.endedAt == [3])
    }
}

// Implements only what every connection had before #90.
private struct EarlierConnection: BluetoothConnection {
    let generation = UUID()
    let frame: Data
    func writeAuthentication(_ bytes: Data) -> SendOutcome { .notSent }
    func readAuthentication() throws -> BluetoothPacket { throw BluetoothFailure.disconnected }
    func readOnlyWindow(command: UInt16, body: Data) -> [Data] { [frame] }
    func notices() -> AsyncStream<BluetoothNotice> { AsyncStream { $0.finish() } }
    func close() {}
}

@Suite struct BluetoothWindowReaderTests {
    private static let anyReply: BluetoothWindowCheck = { _ in true }

    @Test func earlierImplementationNeverReportsAnEarlyEnd() async throws {
        let frame = try countFrame(8), connection: any BluetoothConnection = EarlierConnection(frame: frame)
        let reply = try await connection.readOnlyWindow(command: 0x42, body: Data(), until: Self.anyReply)
        #expect(reply == BluetoothWindowReply(replies: [frame], endedEarly: false))
    }

    @Test func withoutACheckTheWindowStillLastsThreeSeconds() async throws {
        let frame = try countFrame(8)
        var endedAt = 0.0
        let result = await openWindow(until: nil) { reader, generation in
            endedAt = driveWindow(reader, generation: generation, [Arrival(0.25, frame), Arrival(2.75, frame)]).endedAt
        }
        #expect(endedAt == 3)
        #expect(BluetoothWindowReader.limitSeconds == 3)
        #expect(try result.get() == BluetoothWindowReply(replies: [frame, frame], endedEarly: false))
    }

    // Even a check that accepts anything cannot end a window without a whole reply.
    @Test func checkIsNotAskedBeforeAWholeReply() async throws {
        let frame = try countFrame(8), push = try Frame(command: 0x0150).encoded()
        let result = await openWindow(until: Self.anyReply) { reader, generation in
            for bytes in [push, frame.prefix(9)] {
                do { try reader.append(BluetoothPacket(generation: generation, bytes: bytes)) } catch { Issue.record(error) }
                #expect(reader.pending.window != nil)
            }
            do { try reader.append(BluetoothPacket(generation: generation, bytes: Data(frame.dropFirst(9)))) } catch { Issue.record(error) }
            #expect(reader.pending.window == nil)
        }
        #expect(try result.get() == BluetoothWindowReply(replies: [frame], endedEarly: true))
    }

    @Test func lateBytesAndTheOldTimerChangeNothingAfterAnEarlyEnd() async throws {
        let frame = try countFrame(8), other = try countFrame(9), error = try Frame(command: 0x0543).encoded()
        var damaged = other; damaged[9] ^= 1
        let late = [other, error, damaged, other.prefix(5)]
        let result = await openWindow(until: Self.anyReply) { reader, generation in
            do {
                try reader.append(BluetoothPacket(generation: generation, bytes: frame))
                for bytes in late { try reader.append(BluetoothPacket(generation: generation, bytes: Data(bytes))) }
                try reader.expire()
                try reader.control.finishStream() // what the disconnect callback checks
            } catch { Issue.record(error) }
        }
        #expect(try result.get() == BluetoothWindowReply(replies: [frame], endedEarly: true))
    }

    enum Event: Sendable { case reply, timer, cancel, disconnect }
    // A second resume of a checked continuation would stop the test process.
    static let orders: [([Event], String)] = [
        ([.reply, .timer, .cancel, .disconnect], "early"), ([.reply, .cancel, .timer], "early"), ([.reply, .disconnect, .timer], "early"),
        ([.cancel, .reply, .timer], "CancellationError()"), ([.disconnect, .reply, .timer], "disconnected"), ([.timer, .reply, .cancel], "timeout")
    ]
    @Test(arguments: BluetoothWindowReaderTests.orders)
    func firstEventSettlesTheWaiterOnce(events: [Event], expected: String) async throws {
        let frame = try countFrame(8)
        let result = await openWindow(until: Self.anyReply) { reader, generation in
            for event in events {
                switch event {
                case .reply: try? reader.append(BluetoothPacket(generation: generation, bytes: frame))
                case .timer: try? reader.expire()
                case .cancel: reader.pending.failOperations(CancellationError())
                case .disconnect: reader.pending.finish(BluetoothFailure.disconnected)
                }
                #expect(reader.pending.window == nil)
            }
        }
        switch result {
        case .success(let reply): #expect(expected == "early" && reply.endedEarly && reply.replies == [frame])
        case .failure(let error): #expect(String(describing: error) == expected)
        }
    }
}

// MARK: The whole path, from BluetoothCardAccess to the window reader

private actor TimedLedger {
    private(set) var opened = 0
    private(set) var open: Set<UUID> = []
    private(set) var mostOpen = 0
    private(set) var requests: [UInt16] = []
    private(set) var waits: [Double] = []
    var waited: Double { waits.reduce(0, +) }
    private(set) var broken = 0
    func didOpen(_ id: UUID) { opened += 1; open.insert(id); mostOpen = max(mostOpen, open.count) }
    func didClose(_ id: UUID) { open.remove(id) }
    func willRead(_ command: UInt16) -> Int { requests.append(command); return requests.count }
    func didRead(_ seconds: Double, broken: Bool) { waits.append(seconds); if broken { self.broken += 1 } }
}
// Request number (from 1), command, and the requested rows for a page.
private typealias CardScript = @Sendable (Int, UInt16, ClosedRange<Int>?) throws -> [Arrival]

private actor TimedPhysical: BluetoothConnection {
    nonisolated let generation: UUID
    private let ledger: TimedLedger
    private let script: CardScript
    private let endsEarly: Bool
    private let reader: BluetoothWindowReader
    private var blocks: [Data]
    private let notice = AsyncStream<BluetoothNotice>.makeStream()

    init(generation: UUID, ledger: TimedLedger, endsEarly: Bool, script: @escaping CardScript) throws {
        self.generation = generation; self.ledger = ledger; self.endsEarly = endsEarly; self.script = script
        reader = BluetoothWindowReader(generation: generation)
        let serial = Data("SYNTHETIC-01".utf8)
        let information = Data([0x81, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5, 3, 0, 0, 0])
        let identity = Data([0x82]) + serial + Data(repeating: 0, count: 15 - serial.count)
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
        guard blocks.isEmpty else { throw BluetoothFailure.busy }
        let number = await ledger.willRead(command)
        let bytes = Array(body)
        func word(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << ($1 * 8) } }
        let arrivals = try script(number, command, command == 0x43 ? word(0)...word(4) : nil)
        var run = (endedAt: 0.0, broken: false)
        let result: WindowResult
        do {
            result = .success(try await withCheckedThrowingContinuation { continuation in
                do { try reader.begin(command: command, body: body, until: endsEarly ? isComplete : nil, reply: continuation) }
                catch { continuation.resume(throwing: error); return }
                run = driveWindow(reader, generation: generation, arrivals)
            })
        } catch { result = .failure(error) }
        if run.broken { notice.continuation.yield(.disconnected) }
        await ledger.didRead(run.endedAt, broken: run.broken)
        return try result.get()
    }
    func notices() -> AsyncStream<BluetoothNotice> { notice.stream }
    func report(_ value: BluetoothNotice) { notice.continuation.yield(value) }
    // The native driver also reports the disconnect that the caller asked for.
    func close() async { notice.continuation.yield(.disconnected); notice.continuation.finish(); await ledger.didClose(generation) }
}
private actor TimedRadio: BluetoothRadio {
    let ledger = TimedLedger()
    private let endsEarly: Bool
    private let script: CardScript
    private var latest: TimedPhysical?
    private let card = BluetoothAdvertisement(id: UUID(), name: "Get-Synthetic", companyID: 0x544a,
        manufacturerData: Data([0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0, 0, 0, 2, 5]))
    init(endsEarly: Bool = true, script: @escaping CardScript) { self.endsEarly = endsEarly; self.script = script }
    func availability() -> BluetoothAvailability { .available }
    func waitForAuthorization() -> BluetoothAvailability { .available }
    func scan(generation: UUID, report: @escaping @Sendable (BluetoothScanEvent) -> Void) {
        report(.started(generation)); report(.discovered(generation, card))
    }
    func connect(id: UUID, generation: UUID) async throws -> any BluetoothConnection {
        let link = try TimedPhysical(generation: generation, ledger: ledger, endsEarly: endsEarly, script: script)
        await ledger.didOpen(generation)
        latest = link
        return link
    }
    // Nil when nothing is connected: then nobody could report that the card has left.
    func openLink() async -> TimedPhysical? {
        guard let latest, await ledger.open.contains(latest.generation) else { return nil }
        return latest
    }
}
private func connect(_ radio: TimedRadio) async throws -> BluetoothCardAccess {
    let access = try BluetoothCardAccess(radio: radio)
    let card = try #require(try await access.discover().first)
    _ = try await access.connect(card.id, device: deviceKey, transport: transportKey)
    return access
}
private let deviceKey = String(repeating: "11", count: 16), transportKey = String(repeating: "22", count: 16)
// The same path without BluetoothCardAccess, for single requests and wrapped adapters.
private func connectReader(_ radio: TimedRadio) async throws -> (sessions: SessionCoordinator, session: SessionContext, reader: BluetoothListingAdapter) {
    let credentials = CardCredentials()
    try await credentials.install(device: deviceKey, transport: transportKey)
    let connections = BluetoothConnectionAdapter(radio: radio, credentials: credentials)
    let sessions = try SessionCoordinator(adapter: connections)
    let card = try #require(try await sessions.discover().first)
    let session = try await sessions.connect(to: card.id, keys: try await credentials.keys())
    return (sessions, session, BluetoothListingAdapter(sessions: sessions, connections: connections))
}
private func authorizeFirst(_ access: BluetoothCardAccess, _ snapshot: ListSnapshot) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("koe-list-timing-\(UUID())")
    _ = try await access.makeDownloadSource(CardDownloadAuthorization(snapshot: snapshot, targets: [try #require(snapshot.entries.first)],
        outputDirectory: directory, confirmedTargets: true, confirmedOutput: true))
}
// Passes every request on unchanged, like the review of a download in #80.
private struct ForwardingListing: ListingAdapter {
    let reader: BluetoothListingAdapter
    func independentCount(_ request: ListingRequest) async throws -> ListingCountReply { try await reader.independentCount(request) }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply { try await reader.window(request) }
}
// A count answers after 0.125 s and a page after 0.25 s.
private func steadyCard(_ total: Int) -> CardScript {
    { _, _, range in
        if let range { return [Arrival(0.25, try listingFrame(range))] }
        return [Arrival(0.125, try countFrame(total))]
    }
}
// The same card, but one request is also answered with a larger total, late in its window.
private func cardWithLateTotal(_ total: Int, request late: Int) -> CardScript {
    { number, command, range in
        let extra = number == late ? [Arrival(2.75, try countFrame(total + 1))] : []
        return try steadyCard(total)(number, command, range) + extra
    }
}

@Suite struct CardListTimingTests {
    @Test(arguments: [50, 100, 300, 1000])
    func requestsStayTheSameAndWaitingFollowsTheReplies(total: Int) async throws {
        let pages = (total + 4) / 5, requests = 1 + 2 * pages
        var names: [[String]] = []
        for (endsEarly, expected) in [(true, Double(pages) * 0.125 + Double(pages) * 0.25 + 3), (false, Double(requests) * 3)] {
            let radio = TimedRadio(endsEarly: endsEarly, script: steadyCard(total)), access = try await connect(radio)
            let result = try await access.refresh()
            #expect(result.isDownloadReady)
            names.append(result.snapshot.entries.map(\.originalName))
            #expect(await radio.ledger.requests.count == requests)
            #expect(await radio.ledger.opened == requests + 1) // every request still has its own connection
            #expect(await radio.ledger.waited == expected)
            await access.disconnect()
        }
        #expect(names[0] == (1...total).map { "synthetic-\($0)" })
        #expect(names[0] == names[1])
    }

    static let waits: [(Int, [Double])] = [(0, [0.125, 3]), (5, [0.125, 0.25, 3]), (8, [0.125, 0.25, 0.125, 0.25, 3])]
    @Test(arguments: CardListTimingTests.waits)
    func onlyTheLastCountKeepsItsWholeWindow(total: Int, waits: [Double]) async throws {
        let radio = TimedRadio(script: steadyCard(total)), access = try await connect(radio)
        #expect(try await access.refresh().isDownloadReady)
        #expect(await radio.ledger.waits == waits)
        #expect(await radio.ledger.open.count == 1)
        #expect(await radio.ledger.mostOpen == 1)
        // The next read closes that connection first and follows the same rule.
        #expect(try await access.refresh().isDownloadReady)
        #expect(await radio.ledger.waits == waits + waits)
        #expect(await radio.ledger.mostOpen == 1)
        await access.disconnect()
        #expect(await radio.ledger.open.isEmpty)
    }

    static let departures: [(BluetoothNotice, ConnectionIssue)] = [
        (.disconnected, .interrupted), (.poweredOff, .bluetoothOff), (.permissionLost, .permissionDenied)
    ]
    // The app clears its list and selection on this state. The time limit only bounds a failure.
    @Test(.timeLimit(.minutes(1)), arguments: [0, 8], CardListTimingTests.departures)
    func noticeAfterACompleteListStillEndsTheSession(total: Int, departure: (BluetoothNotice, ConnectionIssue)) async throws {
        let radio = TimedRadio(script: steadyCard(total)), access = try await connect(radio)
        #expect(try await access.refresh().isDownloadReady)
        #expect(await access.sessions.status() == .ready)
        let link = try #require(await radio.openLink())
        let states = await access.sessions.states()
        await link.report(departure.0)
        var issue: ConnectionIssue?
        for await state in states { if case .failed(let value) = state { issue = value; break } }
        #expect(issue == departure.1)
        await #expect(throws: (any Error).self) { try await access.sessions.currentSession() }
        await access.disconnect()
    }

    @Test(arguments: [(0, 2), (8, 5)])
    func lateTotalInTheLastWindowIsFound(total: Int, last: Int) async throws {
        let radio = TimedRadio(script: cardWithLateTotal(total, request: last)), access = try await connect(radio)
        let result = try await access.refresh()
        #expect(result.failure == .countChanged)
        #expect(!result.isDownloadReady)
        #expect(await radio.ledger.requests.count == last)
        #expect(await radio.ledger.waits.last == 3)
        #expect(await radio.openLink() != nil)
        await access.disconnect()
    }

    // One count by itself: permission decides both the waiting and the connection.
    @Test(arguments: [true, false])
    func earlyEndClosesTheConnectionAtOnceAndKeepsTheSession(mayEndEarly: Bool) async throws {
        let radio = TimedRadio(script: steadyCard(8)), (sessions, session, reader) = try await connectReader(radio)
        for _ in 1...2 {
            #expect(try await reader.independentCount(ListingRequest(session: session, mayEndEarly: mayEndEarly)).count == 8)
            #expect(await radio.ledger.waits.last == (mayEndEarly ? 0.125 : 3))
            #expect(await radio.ledger.open.count == (mayEndEarly ? 0 : 1))
            #expect(try await sessions.currentSession() == session)
        }
        #expect(await radio.ledger.mostOpen == 1)
        await sessions.disconnect()
    }

    @Test func adapterThatForwardsRequestsKeepsTheRule() async throws {
        let radio = TimedRadio(script: steadyCard(8)), (sessions, _, reader) = try await connectReader(radio)
        let result = try await RecordingListing(sessions: sessions, adapter: ForwardingListing(reader: reader)).refresh()
        #expect(result.isDownloadReady)
        #expect(await radio.ledger.waits == [0.125, 0.25, 0.125, 0.25, 3])
        #expect(await radio.ledger.open.count == 1)
        await sessions.disconnect()
    }

    // Before #90 every window was a full one, and the last connection stayed open.
    @Test func fullWindowKeepsItsConnectionAsBefore() async throws {
        let radio = TimedRadio(endsEarly: false, script: steadyCard(8)), access = try await connect(radio)
        #expect(try await access.refresh().isDownloadReady)
        #expect(await radio.ledger.open.count == 1)
        await access.disconnect()
        #expect(await radio.ledger.open.isEmpty)
    }

    // The list before a download follows the same rule, but closes every connection itself.
    @Test func listUnderADownloadAuthorizationAlsoEndsEarly() async throws {
        let radio = TimedRadio(script: steadyCard(8)), access = try await connect(radio)
        let snapshot = try await access.refresh().snapshot
        try await authorizeFirst(access, snapshot)
        #expect(try await access.snapshot().entries == snapshot.entries)
        #expect(await radio.ledger.waits.dropFirst(5) == [0.125, 0.25, 0.125, 0.25, 3])
        #expect(await radio.ledger.open.isEmpty)
        await access.disconnect()
    }

    @Test func lateTotalInTheLastWindowBeforeADownloadIsFound() async throws {
        let radio = TimedRadio(script: cardWithLateTotal(8, request: 10)), access = try await connect(radio)
        try await authorizeFirst(access, try await access.refresh().snapshot)
        await #expect(throws: ListingFailure.countChanged) { try await access.snapshot() }
        #expect(await radio.ledger.requests.count == 10)
        await access.disconnect()
    }

    // Records the known gap: this read no longer sees what follows a complete reply. The
    // same arrivals inside a full window are refused.
    @Test(arguments: [true, false])
    func contradictionAfterACompletePageIsSeenOnlyByAFullWindow(endsEarly: Bool) async throws {
        let radio = TimedRadio(endsEarly: endsEarly) { _, _, range in
            guard let range else { return [Arrival(0.125, try countFrame(8))] }
            return [Arrival(0.25, try listingFrame(range)), Arrival(0.5, try rowFrame("1,synthetic-1,20260101000000,74;"))]
        }
        let access = try await connect(radio), result = try await access.refresh()
        #expect(result.isDownloadReady == endsEarly)
        let expected: ListingFailure? = endsEarly ? nil : .protocolFailure(.invalidList)
        #expect(result.failure == expected)
        #expect(await radio.ledger.broken == 0)
        if endsEarly { #expect(result.snapshot.entries.map(\.byteCount) == Array(repeating: 73, count: 8)) }
        await access.disconnect()
    }

    // A late total is not read by the request it belongs to, but a card that keeps
    // reporting it is caught by the count after the page.
    @Test func changedTotalIsFoundByTheCountAfterThePage() async throws {
        let radio = TimedRadio { number, _, range in
            if let range { return [Arrival(0.25, try listingFrame(range))] }
            if number == 1 { return [Arrival(0.125, try countFrame(8)), Arrival(0.5, try countFrame(9))] }
            return [Arrival(0.125, try countFrame(9))]
        }
        let access = try await connect(radio), result = try await access.refresh()
        #expect(result.failure == .countChanged)
        #expect(result.snapshot.completeness != .complete)
        #expect(await radio.ledger.requests == [0x42, 0x43, 0x42])
        // Known gap: a read that stops at an early count leaves no connection to watch.
        #expect(await radio.openLink() == nil)
        #expect(await access.sessions.status() == .ready)
        await access.disconnect()
    }
}
