import KoeDownload
import Testing
@testable import KoeAppCore

/// Bluetooth never says that the card's connection has ended. Nothing may wait for it
/// without a limit, and the card is busy until it has ended after all.
@MainActor @Suite(.timeLimit(.minutes(1))) struct StuckClosingTests {
    enum Ending: CaseIterable, Sendable { case batch, downloads, app }

    // The hotspot's connection is given up first. Then each ending meets it once more.
    @Test(arguments: Ending.allCases) func givenUpHotspotConnectionHoldsNothingUp(ending: Ending) async throws {
        let closing = StuckClosing(), fixture = try await WiFiFixture(closing: closing)
        #expect(await fixture.offer())
        await closing.shut()
        fixture.network.start()
        #expect(await fixture.isOver())
        // The card confirmed that its hotspot is off, but its list cannot be read.
        #expect(fixture.report?.hotspot == .closed && fixture.downloads.phase == .paused(.originalUnknown))
        #expect(fixture.base.results == [.saved])
        switch ending {
        case .batch: await fixture.perform(.end)
        case .downloads: #expect(await fixture.stopDownloads())
        case .app: #expect(await fixture.closeLibrary())
        }
        #expect(await closing.isShut) // Bluetooth was not waited for
        #expect(fixture.downloads.phase == .finished(ending == .batch ? .partial : .cancelled))
        expectNothingIsSaidOfTheConnection(fixture.downloads)
        #expect(fixture.base.results == [.saved] && fixture.base.originals == [.unknown])
        #expect(!fixture.downloads.holdsLibrary && !fixture.base.sleep.isHeld)
        if ending != .app { #expect(try await fixture.base.copies(["one"]) == [.inLibrary]) }
        try await expectBusyUntilClosed(fixture.base.card, closing)
        if ending == .app { fixture.server.stop() } else { await fixture.close() }
    }

    enum Step: CaseIterable, Sendable { case checking, receiving }

    // Without a hotspot, also in the middle of a request that will never be answered.
    @Test(arguments: Step.allCases) func stuckConnectionDoesNotHoldUpABluetoothDownload(step: Step) async throws {
        let closing = StuckClosing(), fixture = try await DownloadFixture(["one", "two"], transfer: .stalls(after: 10), closing: closing)
        switch step {
        case .checking: #expect(await fixture.startUntilFirstCheck())
        case .receiving:
            fixture.start()
            #expect(await fixture.card.wait { fixture.downloads.phase == .running(.receiving) })
        }
        await closing.shut()
        #expect(await fixture.app.close())
        #expect(await closing.isShut)
        #expect(fixture.downloads.phase == .finished(.cancelled) && fixture.results == [.cancelled, .cancelled])
        expectNothingIsSaidOfTheConnection(fixture.downloads)
        #expect(!fixture.downloads.holdsLibrary)
        try await expectBusyUntilClosed(fixture.card, closing)
    }

    @Test func stuckConnectionDoesNotHoldUpTheDisconnect() async throws {
        let closing = StuckClosing(), fixture = try await DownloadFixture(closing: closing)
        await closing.shut()
        fixture.card.model.disconnect()
        await fixture.card.model.settle()
        #expect(await closing.isShut && fixture.card.model.notice == .disconnected)
        try await expectBusyUntilClosed(fixture.card, closing)
        await fixture.app.close()
    }

    /// The batch is over, but the connection is not.
    private func expectNothingIsSaidOfTheConnection(_ downloads: DownloadModel) {
        let said = [DownloadText().announcement(downloads.phase), CardNotice.downloadEnded.text].compactMap { $0 }
        #expect(said.count == 2 && said.allSatisfy { $0.contains("请重新连接录音卡") && !$0.contains("断开") })
    }

    /// The card is asked for nothing until it is free. Then the next scan simply works.
    private func expectBusyUntilClosed(_ card: CardFixture, _ closing: StuckClosing) async throws {
        let scans = await card.radio.scans, attempts = await card.radio.attempts
        await card.scan()
        #expect(card.model.phase == .problem(.unknown))
        #expect(await card.radio.scans == scans)
        #expect(await card.radio.attempts == attempts)
        #expect(await card.radio.openLinks == 1)
        await closing.open()
        #expect(await card.wait { await card.radio.openLinks == 0 })
        #expect(await card.wait {
            await card.scan()
            return card.model.phase == .choosing
        })
        await card.connect()
        #expect(card.model.connectedCard != nil)
        card.model.disconnect()
        await card.model.settle()
        #expect(await card.radio.openLinks == 0)
    }
}
