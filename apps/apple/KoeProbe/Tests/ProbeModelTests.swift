import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeTestSupport
@testable import KoeProbeCore

private struct PresentationList: ListingAdapter {
    func independentCount(_ request: ListingRequest) -> ListingCountReply { ListingCountReply(request: request, count: 1) }
    func window(_ request: ListingWindowRequest) throws -> ListingWindowReply {
        ListingWindowReply(request: request, notifications: [try Frame(command: 0x43, body: Data("1,synthetic,20260101000000,73;".utf8)).encoded()])
    }
}
private actor PresentationRuntime: ProbeModelRuntime {
    let events = AsyncStream<ConnectionStatus>.makeStream(bufferingPolicy: .bufferingNewest(32))
    let session: SessionContext
    let result: ListingReadResult
    let card = AdvertisedCard(name: "Get-Synthetic", companyID: 0x544a, manufacturerData: nil)
    var current: SessionContext?
    var held: String?
    var pending: CheckedContinuation<Void, Never>?
    var disconnectHeld = false
    var disconnectWaiters: [CheckedContinuation<Void, Never>] = []
    var disconnectCalls = 0
    var disconnectReturns = 0
    init(session: SessionContext, result: ListingReadResult) { self.session = session; self.result = result; current = session }
    func states() -> AsyncStream<ConnectionStatus> { events.stream }
    func currentSession() throws -> SessionContext { guard let current else { throw SessionFailure.unavailable }; return current }
    func verify(_ context: SessionContext) async throws { await wait("verify"); guard current == context else { throw SessionFailure.staleSession } }
    func emit(_ status: ConnectionStatus) {
        switch status { case .failed, .disconnected: current = nil; case .ready: current = session; default: break }
        events.continuation.yield(status)
    }
    func emitReady(_ new: SessionContext) { current = new; events.continuation.yield(.ready) }
    func hold(_ kind: String) { held = kind }
    func wait(_ kind: String) async { if held == kind { await withCheckedContinuation { pending = $0 } } }
    func registered() -> Bool { pending != nil }
    func release() { held = nil; let c = pending; pending = nil; c?.resume() }
    func discover() async -> [AdvertisedCard] { await wait("scan"); return [card] }
    func connect(_ id: UUID, device: String, transport: String) async { await wait("connect") }
    func refresh() async -> ListingReadResult { await wait("list"); return result }
    func holdDisconnect() { disconnectHeld = true }
    func disconnectRegistered() -> Bool { !disconnectWaiters.isEmpty }
    func disconnectCounts() -> (Int, Int) { (disconnectCalls, disconnectReturns) }
    func releaseDisconnect() {
        disconnectHeld = false
        let waiting = disconnectWaiters; disconnectWaiters.removeAll()
        for c in waiting { c.resume() }
    }
    func disconnect() async {
        disconnectCalls += 1; emit(.disconnected)
        if disconnectHeld { await withCheckedContinuation { disconnectWaiters.append($0) } }
        disconnectReturns += 1
    }
}
@MainActor private func presentationEventually(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<10000 { if await condition() { return }; await Task.yield() }
    throw SessionFailure.unavailable
}
@MainActor private func preparedPresentation() async throws -> (ProbeModel, PresentationRuntime) {
    let session = SessionContext(generation: UUID(), identity: .verifiedSerial("SYNTHETIC-MODEL"),
        firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5"))
    let result = try await RecordingListing(sessions: SessionStub(context: session), adapter: PresentationList()).refresh()
    let runtime = PresentationRuntime(session: session, result: result), model = ProbeModel(runtime: runtime)
    model.confirmed = true; model.selected = await runtime.card.id
    await model.observe(); model.scan(); await model.waitForOperation(); model.connect(); await model.waitForOperation(); await runtime.emit(.ready)
    try await presentationEventually { model.ready }
    model.list(); await model.waitForOperation()
    try #require(model.summary.contains("当次清单完整"))
    return (model, runtime)
}
@Suite @MainActor struct ProbeModelTests {
    @Test(arguments: [false, true])
    func cancelClearsImmediatelyAndStaysBusyUntilDisconnectAndPriorOperationFinish(heldList: Bool) async throws {
        let (model, runtime) = try await preparedPresentation()
        try #require(!model.candidates.isEmpty && model.selected != nil)
        model.deviceKey = "SYNTHETIC-INPUT"; model.transportKey = "SYNTHETIC-INPUT"
        if heldList {
            await runtime.hold("list"); model.list()
            try await presentationEventually { await runtime.registered() }
        }
        await runtime.holdDisconnect()
        let cancelling = Task { @MainActor in await model.cancel() }
        try await presentationEventually { await runtime.disconnectRegistered() }
        // Acknowledge the terminal event while the disconnect method is still
        // held; readiness alone would also be false before consume executes.
        try await presentationEventually { model.status.hasPrefix("已断开") }
        #expect(model.busy && !model.ready)
        #expect(model.deviceKey.isEmpty && model.transportKey.isEmpty)
        #expect(model.candidates.isEmpty && model.selected == nil)
        #expect(model.rows.isEmpty && !model.summary.contains("当次清单完整"))
        await runtime.emit(.failed(.interrupted))
        try await presentationEventually { model.status == ProbeModel.message(.interrupted) }
        #expect(model.busy)
        let cancellingStatus = model.status
        model.scan()
        #expect(model.busy && model.status == cancellingStatus)
        await runtime.releaseDisconnect()
        if heldList {
            try await presentationEventually { await runtime.disconnectCounts().1 == 1 }
            #expect(model.busy) // the cancelled, noncooperating list still owns cleanup
            await runtime.release()
        }
        await cancelling.value
        #expect(!model.busy && !model.ready)
        #expect(model.deviceKey.isEmpty && model.transportKey.isEmpty)
        #expect(model.candidates.isEmpty && model.selected == nil)
    }

    @Test func repeatedCancelsShareCleanupAndLaterCancelStartsAFreshCleanup() async throws {
        let (model, runtime) = try await preparedPresentation()
        model.deviceKey = "SYNTHETIC-INPUT"; model.transportKey = "SYNTHETIC-INPUT"
        await runtime.hold("list"); model.list()
        try await presentationEventually { await runtime.registered() }
        await runtime.holdDisconnect()
        let first = Task { @MainActor in await model.cancel() }
        try await presentationEventually { await runtime.disconnectRegistered() }
        try await presentationEventually { model.status.hasPrefix("已断开") }
        var enteredSecond = false
        let second = Task { @MainActor in enteredSecond = true; await model.cancel() }
        try await presentationEventually { enteredSecond }
        #expect(model.busy)
        await runtime.releaseDisconnect()
        try await presentationEventually { await runtime.disconnectCounts().1 >= 1 }
        #expect(model.busy)
        await runtime.release()
        await first.value; await second.value
        #expect(await runtime.disconnectCounts().0 == 1)
        #expect(!model.busy && model.candidates.isEmpty && model.selected == nil)
        #expect(model.deviceKey.isEmpty && model.transportKey.isEmpty)
        model.scan(); await model.waitForOperation()
        try #require(!model.candidates.isEmpty)
        await runtime.holdDisconnect()
        let later = Task { @MainActor in await model.cancel() }
        try await presentationEventually { await runtime.disconnectRegistered() }
        #expect(model.busy && model.candidates.isEmpty && model.selected == nil)
        await runtime.releaseDisconnect(); await later.value
        #expect(await runtime.disconnectCounts().0 == 2)
        #expect(!model.busy && model.candidates.isEmpty && model.selected == nil)
    }

    @Test func connectCompletionAloneCannotDeclareReadiness() async throws {
        let (model, runtime) = try await preparedPresentation()
        model.connect(); await model.waitForOperation()
        #expect(!model.ready)
        #expect(!model.summary.contains("当次清单完整"))
        await runtime.emit(.ready)
        try await presentationEventually { model.ready }
    }
    @Test func oldGenerationResultCannotPopulateANewReadySession() async throws {
        let (model, runtime) = try await preparedPresentation()
        await runtime.hold("list"); model.list()
        try await presentationEventually { await runtime.registered() }
        let old = await runtime.session
        let replacement = SessionContext(generation: UUID(), identity: old.identity, firmware: old.firmware)
        await runtime.emitReady(replacement)
        try await presentationEventually { !model.busy }
        #expect(model.ready)
        await runtime.release(); await model.waitForOperation()
        #expect(model.ready && model.rows.isEmpty)
        #expect(!model.summary.contains("当次清单完整"))
        #expect(!model.status.contains("只读清单核对通过"))
    }
    @Test func failureAfterReadDuringVerificationCannotPublishTheOldResult() async throws {
        let (model, runtime) = try await preparedPresentation()
        await runtime.hold("verify"); model.list()
        try await presentationEventually { await runtime.registered() }
        await runtime.emit(.failed(.interrupted))
        try await presentationEventually { !model.ready }
        await runtime.release(); await model.waitForOperation()
        #expect(!model.ready && model.rows.isEmpty)
        #expect(!model.summary.contains("当次清单完整"))
        #expect(!model.status.contains("只读清单核对通过"))
    }

    @Test(arguments: [ConnectionStatus.failed(.interrupted), .disconnected])
    func terminalStateClearsRowsSummaryAndSuccess(status: ConnectionStatus) async throws {
        let (model, runtime) = try await preparedPresentation()
        await runtime.emit(status)
        try await presentationEventually { !model.ready }
        #expect(model.rows.isEmpty)
        #expect(!model.summary.contains("当次清单完整"))
        #expect(!model.status.contains("只读清单核对通过"))
    }
    @Test(arguments: ["scan", "connect", "list"])
    func beginningOperationImmediatelyInvalidatesPreviousCompleteClaim(kind: String) async throws {
        let (model, runtime) = try await preparedPresentation()
        await runtime.hold(kind)
        switch kind { case "scan": model.scan(); case "connect": model.connect(); default: model.list() }
        #expect(!model.summary.contains("当次清单完整"))
        #expect(!model.status.contains("只读清单核对通过"))
        try await presentationEventually { await runtime.registered() }
        await runtime.release(); await model.waitForOperation()
    }
    @Test(arguments: ["connect", "list"])
    func lateSuccessCannotRestoreReadyOrCompleteAfterFailure(kind: String) async throws {
        let (model, runtime) = try await preparedPresentation()
        await runtime.hold(kind)
        if kind == "connect" { model.connect() } else { model.list() }
        try await presentationEventually { await runtime.registered() }
        await runtime.emit(.failed(.interrupted))
        try await presentationEventually { !model.ready }
        await runtime.release(); await model.waitForOperation()
        #expect(!model.ready && model.rows.isEmpty)
        #expect(!model.summary.contains("当次清单完整"))
        #expect(!model.status.contains("只读清单核对通过"))
    }
}
