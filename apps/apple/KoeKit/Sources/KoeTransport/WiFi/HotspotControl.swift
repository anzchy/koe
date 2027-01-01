import Foundation
import KoeProtocol
import os

// Allow-list for the Bluetooth link that owns the hotspot. Command AND body must
// match exactly; delete, clear, clock, upgrade and everything else are refused
// before any byte is written. The file itself is requested over Wi-Fi.
public enum HotspotCommandPolicy {
    public static let command: UInt16 = 0x0140
    public static func validate(command: UInt16, body: Data) throws {
        switch command {
        case Self.command:
            guard body == Data([0]) || body == Data([1]) else { throw TransportFailure.invalidRequest }
        case 0x0050:
            guard body.isEmpty else { throw TransportFailure.invalidRequest }
        default: throw TransportFailure.forbiddenCommand
        }
    }
    public static func encoded(command: UInt16, body: Data) throws -> Data {
        try validate(command: command, body: body)
        return try Frame(command: command, body: body).encoded()
    }
}

// The card answers with the same opcode it also uses for unsolicited notices.
// `submission` is the write that was latest when this frame arrived, stamped by
// the link itself, so a notice received before a command can never answer it.
public struct HotspotReply: Equatable, Sendable {
    public let submission: UUID
    public let isOn: Bool
    public init(submission: UUID, isOn: Bool) { self.submission = submission; self.isOn = isOn }
}

// One authenticated connection reserved for the hotspot until it is closed.
public protocol HotspotLink: Sendable {
    func replies() async throws -> AsyncThrowingStream<HotspotReply, Error>
    func write(command: UInt16, body: Data, submission: UUID) async throws -> SendOutcome
}

// The only way the controller reaches a link. Refusal happens before the link is
// called; the native driver validates the same policy again before its write.
struct HotspotSender: Sendable {
    let link: any HotspotLink
    func send(command: UInt16, body: Data, submission: UUID) async throws -> SendOutcome {
        try HotspotCommandPolicy.validate(command: command, body: body)
        return try await link.write(command: command, body: body, submission: submission)
    }
}

public enum HotspotFailure: Error, Equatable, Sendable {
    case alreadyUsed, notSent, refused, noReply, connectionLost, sendUnconfirmed, cancelled
}
public enum HotspotClosure: Equatable, Sendable {
    case notOpened // no opening command can have reached the card
    case closed // the card confirmed it
    case stillOpen // the card answered, and said the hotspot is on
    case unknown(HotspotFailure) // never report this as closed
}
public struct HotspotRun<Value: Sendable>: Sendable {
    public let result: Result<Value, any Error>
    public let closure: HotspotClosure
}
public struct HotspotTiming: Sendable {
    // For the card's answer, counted from the end of the write.
    public let open: Duration
    public let close: Duration
    public let closeAttempts: Int
    // For the link to take one command. Afterwards it counts as possibly sent.
    public let write: Duration
    // For giving up the Bluetooth connection, see `CardHotspotConnection.end()`.
    public let end: Duration
    // Opening takes about 8 s on the verified card.
    public init(open: Duration = .seconds(30), close: Duration = .seconds(10), closeAttempts: Int = 2,
                write: Duration = .seconds(5), end: Duration = .seconds(10)) {
        self.open = open; self.close = close; self.closeAttempts = max(1, closeAttempts)
        self.write = write; self.end = end
    }
}

// One opening per link. Closing is always attempted once an opening command may
// have reached the card, including after refusal, timeout or cancellation.
public actor HotspotController {
    private enum Verdict { case confirmed, failed(HotspotFailure) }
    private struct Pending {
        let id: UUID
        let wanted: Bool
        var verdict: Verdict?
        var waiter: CheckedContinuation<Verdict, Never>?
    }
    private let sender: HotspotSender
    private let timing: HotspotTiming
    private var pump: Task<Void, Never>?
    private var pending: Pending?
    private var writing: (id: UUID, waiter: CheckedContinuation<SendOutcome, Never>)?
    private var opening: Task<Verdict, Never>?
    private var closing: Task<HotspotClosure, Never>?
    private var mayBeOn = false
    private var on = false // confirmed by the card and not withdrawn since
    private var openingConfirmed = false
    private nonisolated let linkState = OSAllocatedUnfairLock(initialState: false)
    private var lost: Bool {
        get { isLinkLost }
        set { linkState.withLock { $0 = newValue } }
    }
    private var contradicted = false

    public init(link: any HotspotLink, timing: HotspotTiming = HotspotTiming()) { sender = HotspotSender(link: link); self.timing = timing }
    deinit { pump?.cancel() }

    public var isOpen: Bool { on && !lost && closing == nil }
    // The connection has ended, so no command can reach the card any more. Readable
    // without waiting, also while a command is under way.
    package nonisolated var isLinkLost: Bool { linkState.withLock { $0 } }
    // For binding a list check to this one opening: it must have finished while the
    // controller was still unused. A controller never opens twice.
    package private(set) var openingStarted: ContinuousClock.Instant?
    package var isUnused: Bool { opening == nil && closing == nil }

    public func open() async throws {
        guard opening == nil, closing == nil else { throw HotspotFailure.alreadyUsed }
        openingStarted = .now
        let task = Task { await self.performOpen() }
        opening = task
        let verdict = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if case .failed(let failure) = verdict { throw failure }
        guard isOpen else { // confirmed, and withdrawn before this call could go on
            throw lost ? HotspotFailure.connectionLost : closing == nil ? HotspotFailure.refused : HotspotFailure.cancelled
        }
    }
    private func performOpen() async -> Verdict {
        do {
            let stream = try await sender.link.replies()
            pump = Task { [weak self] in
                do { for try await reply in stream { await self?.receive(reply) } } catch {}
                await self?.linkLost()
            }
        } catch { lost = true; return .failed(.connectionLost) }
        guard !Task.isCancelled else { return .failed(.cancelled) }
        return await perform(on: true, timeout: timing.open)
    }

    // Safe to call at any time and more than once. Runs to its own end even if the
    // caller is cancelled, and within the limits of `timing` even if the link never
    // returns from a write. An unconfirmed result may be retried by calling again.
    public func close() async -> HotspotClosure {
        if let closing { return await closing.value }
        let task = Task { await self.performClose() }
        closing = task
        let result = await task.value
        if result != .closed, result != .notOpened, closing == task { closing = nil; on = false }
        return result
    }
    private func performClose() async -> HotspotClosure {
        opening?.cancel()
        _ = await opening?.value
        guard mayBeOn else { return .notOpened }
        var failure = HotspotFailure.noReply
        contradicted = false
        for _ in 0..<timing.closeAttempts {
            guard !lost else { failure = .connectionLost; break }
            switch await perform(on: false, timeout: timing.close) {
            case .confirmed: mayBeOn = false; return .closed
            case .failed(let problem): failure = problem
            }
        }
        // "On" after an unconfirmed opening may be that opening's late answer.
        return contradicted && openingConfirmed && !lost ? .stillOpen : .unknown(failure)
    }

    // Opens, runs the body, and closes whatever happened. The caller still owns
    // the Bluetooth connection, so it can retry an unconfirmed close.
    public func run<Value: Sendable>(_ body: @Sendable () async throws -> Value) async -> HotspotRun<Value> {
        let result: Result<Value, any Error>
        do { try await open(); result = .success(try await body()) } catch { result = .failure(error) }
        return HotspotRun(result: result, closure: await close())
    }

    private func perform(on wanted: Bool, timeout: Duration) async -> Verdict {
        let id = UUID()
        pending = Pending(id: id, wanted: wanted)
        defer { pending = nil }
        if wanted { mayBeOn = true }
        switch await write(wanted, submission: id) {
        case .notSent:
            if wanted { mayBeOn = false }
            else { try? await ContinuousClock().sleep(for: .milliseconds(200)) }
            return .failed(.notSent)
        case .unknown: return .failed(lost ? .connectionLost : .sendUnconfirmed)
        case .sent: break
        }
        let timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: timeout) } catch { return }
            await self?.settle(id, .failed(.noReply))
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let verdict = pending?.verdict { continuation.resume(returning: verdict) }
                else if lost { continuation.resume(returning: .failed(.connectionLost)) }
                else if Task.isCancelled { continuation.resume(returning: .failed(.cancelled)) }
                else { pending?.waiter = continuation }
            }
        } onCancel: { Task { await self.settle(id, .failed(.cancelled)) } }
    }
    // Not ended by cancellation: the next command may not overtake this one. A write that
    // takes too long may still reach the card, so it is `unknown` and never `notSent`.
    private func write(_ wanted: Bool, submission id: UUID) async -> SendOutcome {
        let sender = sender, limit = timing.write
        let timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: limit) } catch { return }
            await self?.written(id, .unknown)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { waiter in
            writing = (id: id, waiter: waiter)
            Task { [weak self] in
                let outcome: SendOutcome
                do { outcome = try await sender.send(command: HotspotCommandPolicy.command, body: Data([wanted ? 1 : 0]), submission: id) }
                catch { outcome = .unknown }
                await self?.written(id, outcome)
            }
        }
    }
    // Only the first result of the current write counts. A late one belongs to an earlier
    // command and must not answer for this one.
    private func written(_ id: UUID, _ outcome: SendOutcome) {
        guard let current = writing, current.id == id else { return }
        writing = nil
        current.waiter.resume(returning: outcome)
    }
    private func settle(_ id: UUID, _ verdict: Verdict) {
        guard var current = pending, current.id == id, current.verdict == nil else { return }
        let waiter = current.waiter
        current.verdict = verdict; current.waiter = nil; pending = current
        waiter?.resume(returning: verdict)
    }
    // Internal for tests, which hand over two replies at once.
    func receive(_ reply: HotspotReply) {
        guard let pending, pending.verdict == nil else {
            if !reply.isOn { on = false } // the card turned it off by itself
            return
        }
        guard reply.submission == pending.id else { return }
        if reply.isOn == pending.wanted {
            // Noted here and not by the waiting call: an "off" may be handled before that goes on.
            if pending.wanted { on = true; openingConfirmed = true }
            settle(pending.id, .confirmed)
        }
        else if pending.wanted { settle(pending.id, .failed(.refused)) }
        else { contradicted = true } // may be late; keep waiting for the real answer
    }
    private func linkLost() {
        lost = true
        if let id = pending?.id { settle(id, .failed(.connectionLost)) }
    }
}
