import Foundation
import Testing
import KoeProtocol
@testable import KoeTransport

// Extends the mandatory suite so the CI command-safety gate runs these too.
extension CommandSafety {
    @Test(.ownThreads) func hotspotSenderRefusesEverythingElseBeforeTheLink() async throws {
        let link = HotspotLinkStub(), sender = HotspotSender(link: link)
        let on = Data([1]), off = Data([0])
        for value in UInt32(0)...UInt32(UInt16.max) {
            let command = UInt16(value)
            for body in [Data(), on, off, Data([2]), Data([1, 0]), Data("synthetic".utf8)] {
                if command == 0x0140, body == on || body == off { continue }
                if command == 0x0050, body.isEmpty { continue }
                let expected: TransportFailure = command == 0x0140 || command == 0x0050 ? .invalidRequest : .forbiddenCommand
                do {
                    _ = try await sender.send(command: command, body: body, submission: UUID())
                    Issue.record("forbidden hotspot-link command was accepted"); return
                } catch let failure as TransportFailure {
                    if failure != expected { Issue.record("unexpected refusal reason"); return }
                }
            }
        }
        #expect(await link.captured().isEmpty)
        // Delete and clear, named, at the frame encoder the native driver uses.
        for command: UInt16 in [0x0041, 0x0044] {
            #expect(throws: TransportFailure.forbiddenCommand) { try HotspotCommandPolicy.encoded(command: command, body: Data()) }
        }
        #expect(try HotspotCommandPolicy.encoded(command: 0x0140, body: on).prefix(9) == Data([0xfc, 0xfc, 0xfc, 0xfc, 0x40, 1, 1, 0, 1]))
        #expect(try await sender.send(command: 0x0140, body: off, submission: UUID()) == .sent)
        #expect(await link.captured().count == 1)
    }
    @Test func wholeHotspotLifeSendsOnlyOnAndOff() async {
        let link = HotspotLinkStub(), hotspot = HotspotController(link: link, timing: steadyHotspot)
        let run = await hotspot.run { 7 }
        #expect(run.closure == .closed)
        #expect(await link.captured() == [.init(command: 0x0140, body: Data([1])), .init(command: 0x0140, body: Data([0]))])
    }
}

private extension HotspotController {
    /// Without a suspension in between, which the stream alone cannot guarantee.
    func receiveTogether(_ replies: [HotspotReply]) { for reply in replies { receive(reply) } }
}

@Suite struct HotspotControlTests {
    private let on = Data([1]), off = Data([0])

    @Test func refusedOrSilentOpeningNeverRunsTheBodyButStillCloses() async {
        let cases: [(HotspotLinkStub.Step, HotspotFailure)] = [(.reply(false), .refused), (.silent, .noReply), (.unknown, .sendUnconfirmed)]
        for (step, failure) in cases {
            let link = HotspotLinkStub([step, .reply(false)])
            let run = await HotspotController(link: link, timing: quickHotspot).run { Issue.record("body ran without a hotspot") }
            #expect(throws: failure) { try run.result.get() }
            #expect(run.closure == .closed)
            #expect(await link.bodies() == [on, off])
        }
    }
    @Test func openingThatWasNotSentNeedsNoClose() async {
        let link = HotspotLinkStub([.notSent])
        let run = await HotspotController(link: link, timing: steadyHotspot).run { 1 }
        #expect(throws: HotspotFailure.notSent) { try run.result.get() }
        #expect(run.closure == .notOpened)
        #expect(await link.bodies() == [on])
    }
    @Test func unconfirmedCloseIsRetriedOnceThenReportedAsUnknown() async {
        let cases: [([HotspotLinkStub.Step], HotspotClosure)] = [
            ([.silent, .silent], .unknown(.noReply)), ([.unknown, .unknown], .unknown(.sendUnconfirmed)),
            ([.notSent, .notSent], .unknown(.notSent)), ([.reply(true), .reply(true)], .stillOpen), ([.silent, .reply(false)], .closed)
        ]
        for (steps, expected) in cases {
            let link = HotspotLinkStub([.reply(true)] + steps)
            let run = await HotspotController(link: link, timing: quickHotspot).run { 1 }
            #expect((try? run.result.get()) == 1) // a saved result is not hidden by a failed close
            #expect(run.closure == expected)
            #expect(await link.bodies() == [on, off, off])
        }
    }
    @Test func unconfirmedCloseCanBeAskedAgain() async throws {
        let link = HotspotLinkStub([.reply(true), .silent, .silent, .reply(false)])
        let hotspot = HotspotController(link: link, timing: quickHotspot)
        try await hotspot.open()
        #expect(await hotspot.close() == .unknown(.noReply))
        #expect(await !hotspot.isOpen)
        #expect(await hotspot.close() == .closed)
        #expect(await hotspot.close() == .closed) // settled: nothing more is sent
        #expect(await link.bodies() == [on, off, off, off])
    }
    @Test func lostBluetoothIsNeverReportedAsClosed() async throws {
        let link = HotspotLinkStub([.reply(true)])
        let hotspot = HotspotController(link: link, timing: steadyHotspot)
        try await hotspot.open()
        await link.disconnect()
        try await downloadEventually { await !hotspot.isOpen }
        #expect(await hotspot.close() == .unknown(.connectionLost))
        let dropping = HotspotLinkStub([.drop])
        let run = await HotspotController(link: dropping, timing: steadyHotspot).run { 1 }
        #expect(throws: HotspotFailure.connectionLost) { try run.result.get() }
        #expect(run.closure == .unknown(.connectionLost))
    }
    @Test func noticesFromBeforeACommandCannotAnswerIt() async {
        let link = HotspotLinkStub([.hold, .reply(false)])
        let hotspot = HotspotController(link: link, timing: quickHotspot)
        let opening = Task { try await hotspot.open() }
        try? await downloadEventually { await link.captured().count == 1 }
        await link.push(true)
        await #expect(throws: HotspotFailure.noReply) { try await opening.value }
        #expect(await hotspot.close() == .closed)
    }
    @Test func cardSwitchingOffByItselfEndsTheOpenState() async throws {
        let link = HotspotLinkStub([.reply(true), .reply(false)])
        let hotspot = HotspotController(link: link, timing: steadyHotspot)
        try await hotspot.open()
        #expect(await hotspot.isOpen)
        await link.answer(false, write: 0)
        try await downloadEventually { await !hotspot.isOpen }
        #expect(await hotspot.close() == .closed)
    }
    // Both notices are handled before the opening call gets to run again. The later one counts.
    @Test func offRightAfterOnIsNotAnOpenHotspot() async throws {
        let link = HotspotLinkStub([.hold, .reply(false)])
        let hotspot = HotspotController(link: link, timing: steadyHotspot)
        let opening = Task { try await hotspot.open() }
        try await downloadEventually { await link.captured().count == 1 }
        let submission = await link.submission(0)
        await hotspot.receiveTogether([HotspotReply(submission: submission, isOn: true), HotspotReply(submission: submission, isOn: false)])
        await #expect(throws: HotspotFailure.refused) { try await opening.value }
        #expect(await !hotspot.isOpen)
        #expect(await hotspot.close() == .closed) // still asked to close
        #expect(await link.bodies() == [on, off])
    }
    // Nobody knows whether the command reached the card, so it must not be called "not sent".
    @Test func openingWriteThatNeverReturnsCountsAsPossiblySent() async throws {
        let link = HotspotLinkStub([.stuck, .reply(false)]), watchdog = link.releasingWritesLater()
        defer { watchdog.cancel() }
        let hotspot = HotspotController(link: link, timing: stuckHotspot)
        await #expect(throws: HotspotFailure.sendUnconfirmed) { try await hotspot.open() }
        #expect(await !hotspot.isOpen)
        await link.finishWrite(0, .notSent) // too late to be believed
        #expect(await hotspot.close() == .closed)
        #expect(await link.bodies() == [on, off])
    }
    @Test func closingWriteThatNeverReturnsIsUnknownAndCanBeAskedAgain() async throws {
        let link = HotspotLinkStub([.reply(true), .stuck, .stuck, .reply(false)]), watchdog = link.releasingWritesLater()
        defer { watchdog.cancel() }
        let hotspot = HotspotController(link: link, timing: stuckHotspot)
        try await hotspot.open()
        #expect(await hotspot.close() == .unknown(.sendUnconfirmed))
        #expect(await link.bodies() == [on, off, off])
        #expect(await hotspot.close() == .closed)
        #expect(await link.bodies() == [on, off, off, off])
        await link.releaseWrites()
    }
    @Test func cancellingDuringAStuckWriteEndsWithinItsLimit() async throws {
        let link = HotspotLinkStub([.stuck, .reply(false)]), watchdog = link.releasingWritesLater()
        defer { watchdog.cancel() }
        // Waiting for the answer alone would take a minute.
        let hotspot = HotspotController(link: link, timing: HotspotTiming(open: .seconds(60), close: .seconds(5), write: .seconds(3)))
        let opening = Task { try await hotspot.open() }
        try await downloadEventually { await link.captured().count == 1 }
        opening.cancel()
        await #expect(throws: HotspotFailure.sendUnconfirmed) { try await opening.value }
        #expect(await hotspot.close() == .closed)
        #expect(await link.bodies() == [on, off])
        await link.releaseWrites()
    }
    // Both writes are stuck. The first one's result arrives while the second one is waited for.
    @Test func lateWriteResultDoesNotAnswerForTheNextCommand() async throws {
        let link = HotspotLinkStub([.stuck, .stuck, .reply(false)]), watchdog = link.releasingWritesLater()
        defer { watchdog.cancel() }
        let hotspot = HotspotController(link: link, timing: HotspotTiming(open: .seconds(5), close: .seconds(5), write: .seconds(4)))
        await #expect(throws: HotspotFailure.sendUnconfirmed) { try await hotspot.open() }
        let closing = Task { await hotspot.close() }
        try await downloadEventually { await link.captured().count == 2 }
        await link.finishWrite(0, .notSent)
        try await ContinuousClock().sleep(for: .milliseconds(100)) // time for a wrong turn
        await link.finishWrite(1, .sent)
        await link.answer(false, write: 1)
        #expect(await closing.value == .closed)
        #expect(await link.bodies() == [on, off]) // and not asked a second time
    }
    @Test func cancellationStillWaitsForAConfirmedClose() async throws {
        let link = HotspotLinkStub([.reply(true), .hold])
        let hotspot = HotspotController(link: link, timing: HotspotTiming(open: .seconds(5), close: .seconds(5)))
        let running = Task { await hotspot.run { try await ContinuousClock().sleep(for: .seconds(60)) } }
        try await downloadEventually { await hotspot.isOpen }
        running.cancel()
        try await downloadEventually { await link.captured().count == 2 }
        await link.answer(false, write: 1)
        let run = await running.value
        #expect(throws: CancellationError.self) { try run.result.get() }
        #expect(run.closure == .closed)
        #expect(await link.bodies() == [on, off])
    }
    @Test func cancellingAPendingOpeningStillSwitchesOff() async throws {
        let link = HotspotLinkStub([.hold, .reply(false)])
        let hotspot = HotspotController(link: link, timing: HotspotTiming(open: .seconds(60), close: .seconds(5)))
        let running = Task { await hotspot.run { 1 } }
        try await downloadEventually { await link.captured().count == 1 }
        running.cancel()
        let run = await running.value
        #expect(throws: HotspotFailure.cancelled) { try run.result.get() }
        #expect(run.closure == .closed)
    }

    @Test func nativeReceiverStampsRepliesAndIgnoresUnrelatedFrames() throws {
        let epoch = UUID(), first = UUID(), second = UUID()
        func packet(_ command: UInt16, _ body: [UInt8]) throws -> BluetoothPacket {
            BluetoothPacket(generation: epoch, bytes: try Frame(command: command, body: Data(body)).encoded())
        }
        var idle = BluetoothControlReceiver(generation: epoch)
        var hotspot = try idle.takeHotspot()
        #expect(throws: BluetoothFailure.busy) { try idle.takeHotspot() }
        #expect(throws: BluetoothFailure.busy) { try idle.beginWindow(command: 0x42, body: Data()) }
        #expect(try hotspot.append(packet(0x0140, [1])).isEmpty) // online notice before any command
        hotspot.submitted(first)
        #expect(try hotspot.append(packet(0x0140, [1])) == [HotspotReply(submission: first, isOn: true)])
        for (command, body): (UInt16, [UInt8]) in [(0x0140, [7]), (0x0140, []), (0x0140, [1, 0]), (0x0150, [1]), (0x0050, [1]), (0x0999, [0])] {
            #expect(try hotspot.append(packet(command, body)).isEmpty)
        }
        hotspot.submitted(second)
        #expect(try hotspot.append(packet(0x0140, [0])) == [HotspotReply(submission: second, isOn: false)])
        #expect(throws: BluetoothFailure.staleGeneration) { try hotspot.append(BluetoothPacket(generation: UUID(), bytes: Data())) }
        var corrupt = try packet(0x0140, [0]).bytes; corrupt[8] ^= 1
        #expect(throws: ProtocolFailure.badCRC) { try hotspot.append(BluetoothPacket(generation: epoch, bytes: corrupt)) }
    }
}
