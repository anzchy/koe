import Foundation
import Synchronization
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

// CI60 diagnostic-only wire v1. Never a capability, authorization or queue model.
// Both test targets link this ONE module. Ordinary tests cache a disabled gate.
enum CIAttributionLabel: String, Codable, CaseIterable, Sendable {
    case txnBefore = "txn_before", txnAfter = "txn_after"
    case workerQueue = "worker_queue", workerAdmission = "worker_admission"
    case workerWork = "worker_work", workerResume = "worker_resume"
    case samplerPulse = "sampler_pulse", canarySubmit = "canary_submit", canaryBody = "canary_body"
    case recorderSleep = "recorder_sleep", recorderOther = "recorder_other"
    var ordinal: Int {
        switch self {
        case .txnBefore: return 0
        case .txnAfter: return 1
        case .workerQueue: return 2
        case .workerAdmission: return 3
        case .workerWork: return 4
        case .workerResume: return 5
        case .samplerPulse: return 6
        case .canarySubmit: return 7
        case .canaryBody: return 8
        case .recorderSleep: return 9
        case .recorderOther: return 10
        }
    }
}
enum CIAttributionKind: String, Codable, Sendable { case sync, envelope, point, recorder }
struct CIAttributionToken: Sendable {
    fileprivate let session: CIAttributionSession
    fileprivate let slot: Int
}
struct CIAttributionEdge: Sendable {
    fileprivate let session: CIAttributionSession
    fileprivate let snapshot: CIAttributionSnapshot?
    fileprivate let tick: UInt64
    fileprivate let active: UInt64
    fileprivate let metrics: CIAttributionMetrics
}
private final class CIAttributionCounter: Sendable {
    private let value = Atomic<UInt64>(0)
    let overflow = Atomic<Bool>(false)
    func add(_ amount: UInt64 = 1) {
        let old = value.wrappingAdd(amount, ordering: .relaxed).oldValue
        if old > UInt64.max - amount { overflow.store(true, ordering: .relaxed) }
    }
    func read() -> UInt64 { value.load(ordering: .relaxed) }
    func leave() { _ = value.wrappingSubtract(1, ordering: .relaxed) }
}
private final class CIAttributionLabelCounter: Sendable {
    let requests = CIAttributionCounter(), begins = CIAttributionCounter()
    let finishes = CIAttributionCounter(), lost = CIAttributionCounter()
}
fileprivate struct CIAttributionSlot: Sendable {
    var label = CIAttributionLabel.workerQueue
    var kind = CIAttributionKind.sync
    var begin: UInt64?
    var end: UInt64?
    var acquired: UInt64?
    var stamp: UInt64?
}
fileprivate struct CIAttributionSnapshot: Sendable {
    let slots: [CIAttributionSlot]
    let count: Int
    let armLo: UInt64?
    let armHi: UInt64?
}
fileprivate struct CIAttributionLabelMetrics: Sendable {
    let requests: UInt64, begins: UInt64, finishes: UInt64, lost: UInt64
}
fileprivate struct CIAttributionMetrics: Sendable {
    let requested: UInt64, finished: UInt64, lockDropped: UInt64, fullDropped: UInt64, finishDropped: UInt64
    let afterFreeze: UInt64, clockFailures: UInt64, observerCalls: UInt64, observerTicks: UInt64
    let counterOverflow: Bool
    let labels: [CIAttributionLabelMetrics]
}
private struct CIAttributionRecord: Encodable {
    let label: CIAttributionLabel
    let kind: CIAttributionKind
    let begin: UInt64
    let end: UInt64?
    let acquired: UInt64?
    let stamp: UInt64?
    let rightCensored: Bool
    enum CodingKeys: String, CodingKey { case label, kind, begin, end, acquired, stamp, rightCensored }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(label, forKey: .label); try c.encode(kind, forKey: .kind); try c.encode(begin, forKey: .begin)
        try c.encode(rightCensored, forKey: .rightCensored)
        if let end { try c.encode(end, forKey: .end) } else { try c.encodeNil(forKey: .end) }
        if let acquired { try c.encode(acquired, forKey: .acquired) } else { try c.encodeNil(forKey: .acquired) }
        if let stamp { try c.encode(stamp, forKey: .stamp) } else { try c.encodeNil(forKey: .stamp) }
    }
}
private struct CIAttributionAggregate: Encodable {
    let label: CIAttributionLabel
    let requests: UInt64, begins: UInt64, finishes: UInt64, lost: UInt64
    let intersecting: Int?, selected: Int, omitted: Int?, openAtCutoff: Int?
    enum CodingKeys: String, CodingKey { case label, requests, begins, finishes, lost, intersecting, selected, omitted, openAtCutoff }
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(label, forKey: .label); try c.encode(requests, forKey: .requests)
        try c.encode(begins, forKey: .begins); try c.encode(finishes, forKey: .finishes); try c.encode(lost, forKey: .lost)
        try c.encode(intersecting, forKey: .intersecting); try c.encode(selected, forKey: .selected)
        try c.encode(omitted, forKey: .omitted); try c.encode(openAtCutoff, forKey: .openAtCutoff)
    }
}
private struct CIAttributionWire: Encodable {
    let schema = 1
    let nonce: String
    let writerPID: Int32
    let writerSessionID: Int32
    let windowSha256: String
    let outcome: String
    let clock = "mach_continuous_time"
    struct Timebase: Encodable { let numer: UInt32; let denom: UInt32 }
    let timebase: Timebase
    struct Window: Encodable {
        let armLo: UInt64?, armHi: UInt64?
        let cutoff: UInt64
        enum CodingKeys: String, CodingKey { case armLo, armHi, cutoff }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            if let armLo { try c.encode(armLo, forKey: .armLo) } else { try c.encodeNil(forKey: .armLo) }
            if let armHi { try c.encode(armHi, forKey: .armHi) } else { try c.encodeNil(forKey: .armHi) }
            try c.encode(cutoff, forKey: .cutoff)
        }
    }
    let window: Window
    struct Initialization: Encodable {
        let gateBegin: UInt64, gateReady: UInt64, begin: UInt64, ready: UInt64
        let coverage = "first_selected_call_earlier_work_unknown"
    }
    let initialization: Initialization
    struct Counts: Encodable {
        let requested: UInt64, stored: Int?, finished: UInt64
        let lockDropped: UInt64, fullDropped: UInt64, finishDropped: UInt64, afterFreeze: UInt64
        let clockFailures: UInt64, activeAtCutoff: UInt64
        let omitted: Int?, openAtCutoff: Int?, unstartedReservations: Int?, selectedRecords: Int
        let counterOverflow: Bool
        enum CodingKeys: String, CodingKey { case requested, stored, finished, lockDropped, fullDropped, finishDropped, afterFreeze, clockFailures, activeAtCutoff, omitted, openAtCutoff, unstartedReservations, selectedRecords, counterOverflow }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(requested, forKey: .requested); try c.encode(stored, forKey: .stored); try c.encode(finished, forKey: .finished)
            try c.encode(lockDropped, forKey: .lockDropped); try c.encode(fullDropped, forKey: .fullDropped); try c.encode(finishDropped, forKey: .finishDropped)
            try c.encode(afterFreeze, forKey: .afterFreeze); try c.encode(clockFailures, forKey: .clockFailures); try c.encode(activeAtCutoff, forKey: .activeAtCutoff)
            try c.encode(omitted, forKey: .omitted); try c.encode(openAtCutoff, forKey: .openAtCutoff); try c.encode(unstartedReservations, forKey: .unstartedReservations)
            try c.encode(selectedRecords, forKey: .selectedRecords); try c.encode(counterOverflow, forKey: .counterOverflow)
        }
    }
    let counts: Counts
    struct Observer: Encodable {
        let calls: UInt64, totalTicks: UInt64
        let meaning = "sum_of_probe_wall_bounds_not_cpu_occupancy"
    }
    let observer: Observer
    let capture: String // available / partial / unavailable, only selected scope
    let flags: [String]
    let aggregates: [CIAttributionAggregate]
    let records: [CIAttributionRecord]
}

// The lock protects fixed storage only; all hot-path acquisitions are try().
// No COW copy exists until frozen=true; after freeze no slot is mutated.
fileprivate final class CIAttributionSession: @unchecked Sendable {
    static let capacity = 2048, selectionLimit = 64, sidecarLimit = 65_536
    let nonce: String, ownerPID: Int32, ownerSessionID: Int32, directory: Int32
    let numer: UInt32, denom: UInt32, gateBegin: UInt64, gateReady: UInt64, initBegin: UInt64, initReady: UInt64
    let frozen = Atomic<Bool>(false)
    private let lock = NSLock()
    private var slots = [CIAttributionSlot](repeating: .init(), count: CIAttributionSession.capacity)
    private var count = 0
    // Independent single publication: unset -> publishing -> ready. Freeze
    // seals any state. Internal zero storage is NEVER exposed as a timestamp.
    private static let armUnset: UInt8 = 0, armPublishing: UInt8 = 1
    private static let armReady: UInt8 = 2, armSealed: UInt8 = 3
    private let armState = Atomic<UInt8>(CIAttributionSession.armUnset)
    private let armLow = Atomic<UInt64>(0), armHigh = Atomic<UInt64>(0)
    private let labels = CIAttributionLabel.allCases.map { _ in CIAttributionLabelCounter() }
    private let requested = CIAttributionCounter(), finished = CIAttributionCounter()
    private let lockDropped = CIAttributionCounter(), fullDropped = CIAttributionCounter(), finishDropped = CIAttributionCounter()
    private let afterFreeze = CIAttributionCounter(), clockFailures = CIAttributionCounter(), active = CIAttributionCounter()
    private let observerCalls = CIAttributionCounter(), observerTicks = CIAttributionCounter()

    init?(nonce: String, begin: UInt64, gateBegin: UInt64, gateReady: UInt64) {
        #if os(macOS)
        guard let tmp = ProcessInfo.processInfo.environment["TMPDIR"], tmp.hasPrefix("/"), !tmp.contains("\0") else { return nil }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for part in tmp.split(separator: "/") {
            guard part != ".", part != ".." else { Darwin.close(fd); return nil }
            let next = openat(fd, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(fd); guard next >= 0 else { return nil }; fd = next
        }
        var st = stat(), tb = mach_timebase_info_data_t()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
              st.st_uid == geteuid(), st.st_mode & 0o077 == 0,
              mach_timebase_info(&tb) == KERN_SUCCESS, tb.numer > 0, tb.denom > 0 else { Darwin.close(fd); return nil }
        let sid = getsid(0)
        guard sid > 0 else { Darwin.close(fd); return nil }
        self.nonce = nonce; ownerPID = getpid(); ownerSessionID = sid; directory = fd
        numer = tb.numer; denom = tb.denom; initBegin = begin
        self.gateBegin = gateBegin; self.gateReady = gateReady
        guard let ready = CIAttributionProbe.rawTick() else { Darwin.close(fd); return nil }
        initReady = ready
        #else
        return nil
        #endif
    }
    deinit {
        #if os(macOS)
        Darwin.close(directory)
        #endif
    }
    private func ownsProcess() -> Bool {
        #if os(macOS)
        return getpid() == ownerPID && getsid(0) == ownerSessionID
        #else
        return false
        #endif
    }
    func overhead(_ begin: UInt64?) {
        guard let begin, let end = CIAttributionProbe.rawTick(), end >= begin else { clockFailures.add(); return }
        observerCalls.add(); observerTicks.add(end - begin)
    }
    func reserve(_ label: CIAttributionLabel, kind: CIAttributionKind, start: Bool, point: Bool = false) -> CIAttributionToken? {
        guard ownsProcess() else { return nil }
        active.add(); defer { active.leave() }
        guard !frozen.load(ordering: .acquiring) else { afterFreeze.add(); return nil }
        requested.add(); let c = labels[label.ordinal]; c.requests.add()
        guard lock.try() else { lockDropped.add(); c.lost.add(); return nil }
        defer { lock.unlock() }
        guard !frozen.load(ordering: .acquiring) else { afterFreeze.add(); return nil }
        guard count < Self.capacity else { fullDropped.add(); c.lost.add(); return nil }
        let tick = start ? CIAttributionProbe.rawTick() : nil
        if start && tick == nil { clockFailures.add(); c.lost.add(); return nil }
        let index = count; count += 1
        slots[index] = .init(label: label, kind: kind, begin: tick, end: point ? tick : nil)
        if start { c.begins.add() }
        if point { c.finishes.add(); finished.add() }
        return .init(session: self, slot: index)
    }
    func start(_ index: Int) {
        guard ownsProcess() else { return }
        active.add(); defer { active.leave() }
        guard !frozen.load(ordering: .acquiring) else { afterFreeze.add(); return }
        guard lock.try() else { finishDropped.add(); return }; defer { lock.unlock() }
        guard !frozen.load(ordering: .acquiring), index >= 0, index < count, slots[index].begin == nil else { return }
        guard let tick = CIAttributionProbe.rawTick() else { clockFailures.add(); return }
        slots[index].begin = tick; labels[slots[index].label.ordinal].begins.add()
    }
    func finish(_ index: Int, acquired: UInt64? = nil, stamp: UInt64? = nil, returned: UInt64? = nil) {
        guard ownsProcess() else { return }
        let tick = returned ?? CIAttributionProbe.rawTick()
        active.add(); defer { active.leave() }
        guard !frozen.load(ordering: .acquiring) else { afterFreeze.add(); return }
        guard lock.try() else { finishDropped.add(); return }; defer { lock.unlock() }
        guard !frozen.load(ordering: .acquiring), index >= 0, index < count, slots[index].end == nil,
              let begin = slots[index].begin else { return }
        guard let tick, tick >= begin else { clockFailures.add(); return }
        if slots[index].kind == .recorder {
            guard returned != nil else { clockFailures.add(); return }
            guard let acquired, let stamp, begin <= acquired, acquired <= stamp, stamp <= tick else { clockFailures.add(); return }
        }
        slots[index].end = tick; slots[index].acquired = acquired; slots[index].stamp = stamp
        labels[slots[index].label.ordinal].finishes.add(); finished.add()
    }
    func arm(low: UInt64?, high: UInt64?) {
        guard ownsProcess(), !frozen.load(ordering: .acquiring) else { return }
        active.add(); defer { active.leave() }
        // Keep the original non-nil ordered-pair acceptance predicate. Later
        // calls never overwrite the first accepted pair; no duplicate flag or
        // new loss/clock-counter meaning is introduced. Unsupported zero ticks
        // are never exposed by the frozen reader below.
        guard !frozen.load(ordering: .acquiring), let low, let high,
              high >= low else { return }
        guard armState.compareExchange(expected: Self.armUnset, desired: Self.armPublishing,
            ordering: .acquiringAndReleasing).exchanged else { return }
        guard !frozen.load(ordering: .acquiring) else { return }
        armLow.store(low, ordering: .relaxed)
        armHigh.store(high, ordering: .relaxed)
        // Single attempt: if freeze sealed publishing, no late ready or retry.
        _ = armState.compareExchange(expected: Self.armPublishing, desired: Self.armReady,
            ordering: .acquiringAndReleasing)
    }
    private func sealArm() -> (low: UInt64?, high: UInt64?) {
        let prior = armState.exchange(Self.armSealed, ordering: .acquiringAndReleasing)
        guard prior == Self.armReady else { return (nil, nil) }
        // Acquire observes release after BOTH relaxed stores. No publisher can
        // change this pair once sealed; unset/publishing is honest unavailable.
        let low = armLow.load(ordering: .relaxed), high = armHigh.load(ordering: .relaxed)
        guard low > 0, low <= high else { return (nil, nil) }
        return (low, high)
    }
    private func metrics() -> CIAttributionMetrics {
        let counters = [requested, finished, lockDropped, fullDropped, finishDropped, afterFreeze, clockFailures, observerCalls, observerTicks, active]
        let overflow = counters.contains { $0.overflow.load(ordering: .relaxed) } || labels.contains {
            [$0.requests, $0.begins, $0.finishes, $0.lost].contains { $0.overflow.load(ordering: .relaxed) }
        }
        return .init(requested: requested.read(), finished: finished.read(), lockDropped: lockDropped.read(), fullDropped: fullDropped.read(),
            finishDropped: finishDropped.read(), afterFreeze: afterFreeze.read(), clockFailures: clockFailures.read(),
            observerCalls: observerCalls.read(), observerTicks: observerTicks.read(), counterOverflow: overflow,
            labels: labels.map { .init(requests: $0.requests.read(), begins: $0.begins.read(), finishes: $0.finishes.read(), lost: $0.lost.read()) })
    }
    func cut(at tick: UInt64) -> CIAttributionEdge? {
        guard ownsProcess(), frozen.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else { return nil }
        let writers = active.read()
        let arm = sealArm() // no ring lock and no wait for a publishing arm
        guard lock.try() else { return .init(session: self, snapshot: nil, tick: tick, active: writers, metrics: metrics()) }
        let snapshot = CIAttributionSnapshot(slots: slots, count: count, armLo: arm.low, armHi: arm.high)
        let frozenMetrics = metrics()
        lock.unlock()
        return .init(session: self, snapshot: snapshot, tick: tick, active: writers, metrics: frozenMetrics)
    }
    func write(_ edge: CIAttributionEdge, payload: Data, outcome: String) {
        #if os(macOS)
        guard ownsProcess(), edge.session === self, payload.count <= 32768,
              ["passed", "watchdog", "otherError"].contains(outcome) else { return }
        let snapshot = edge.snapshot, m = edge.metrics
        var flags: [String] = []
        if snapshot == nil { flags.append("SNAPSHOT_UNAVAILABLE") }
        if snapshot?.armLo == nil || snapshot?.armHi == nil { flags.append("ARM_UNAVAILABLE") }
        if edge.active > 0 { flags.append("IN_FLIGHT_AT_CUTOFF") }
        if m.lockDropped > 0 || m.finishDropped > 0 { flags.append("LOCK_DROP") }
        if m.fullDropped > 0 { flags.append("FULL_DROP") }
        if m.clockFailures > 0 { flags.append("CLOCK_FAILURE") }
        let overflow = m.counterOverflow
        if overflow { flags.append("COUNTER_OVERFLOW") }
        var records: [CIAttributionRecord] = []
        var intersecting = [Int](repeating: 0, count: labels.count), selected = intersecting, opens = intersecting
        var omitted = 0, openCount = 0, unstarted = 0
        if let snapshot {
            let lower = snapshot.armLo
            for slot in snapshot.slots.prefix(snapshot.count) {
                guard let begin = slot.begin else { unstarted += 1; continue }
                guard begin <= edge.tick, lower.map({ (slot.end ?? edge.tick) >= $0 }) ?? true else { continue }
                let ordinal = slot.label.ordinal; intersecting[ordinal] += 1
                let end = slot.end.flatMap { $0 <= edge.tick ? $0 : nil }
                if end == nil { openCount += 1; opens[ordinal] += 1 }
                guard records.count < Self.selectionLimit else { omitted += 1; continue }
                selected[ordinal] += 1
                records.append(.init(label: slot.label, kind: slot.kind, begin: begin, end: end,
                    acquired: slot.acquired.flatMap { $0 <= edge.tick ? $0 : nil },
                    stamp: slot.stamp.flatMap { $0 <= edge.tick ? $0 : nil }, rightCensored: end == nil))
            }
        }
        if omitted > 0 { flags.append("OMITTED") }
        if openCount > 0 { flags.append("OPEN_AT_CUTOFF") }
        if unstarted > 0 { flags.append("UNSTARTED_RESERVATION") }
        let aggregates = CIAttributionLabel.allCases.map { label in
            let i = label.ordinal, c = m.labels[i]
            return CIAttributionAggregate(label: label, requests: c.requests, begins: c.begins, finishes: c.finishes, lost: c.lost,
                intersecting: snapshot == nil ? nil : intersecting[i], selected: selected[i],
                omitted: snapshot == nil ? nil : intersecting[i] - selected[i], openAtCutoff: snapshot == nil ? nil : opens[i])
        }
        let validOrder = snapshot.map { s in
            guard let low = s.armLo, let high = s.armHi else { return false }
            return gateBegin <= gateReady && gateReady <= initBegin && initBegin <= initReady && initReady <= low && low <= high && high <= edge.tick
        } ?? false
        if !validOrder { flags.append("ORDER_UNAVAILABLE") }
        let unusable = snapshot == nil || snapshot?.armLo == nil || snapshot?.armHi == nil || !validOrder || overflow || m.clockFailures > 0
        let wire = CIAttributionWire(nonce: nonce, writerPID: ownerPID, writerSessionID: ownerSessionID,
            windowSha256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined(), outcome: outcome,
            timebase: .init(numer: numer, denom: denom),
            window: .init(armLo: snapshot?.armLo, armHi: snapshot?.armHi, cutoff: edge.tick),
            initialization: .init(gateBegin: gateBegin, gateReady: gateReady, begin: initBegin, ready: initReady),
            counts: .init(requested: m.requested, stored: snapshot?.count, finished: m.finished,
                lockDropped: m.lockDropped, fullDropped: m.fullDropped, finishDropped: m.finishDropped, afterFreeze: m.afterFreeze,
                clockFailures: m.clockFailures, activeAtCutoff: edge.active, omitted: snapshot == nil ? nil : omitted, openAtCutoff: snapshot == nil ? nil : openCount,
                unstartedReservations: snapshot == nil ? nil : unstarted, selectedRecords: records.count, counterOverflow: overflow),
            observer: .init(calls: m.observerCalls, totalTicks: m.observerTicks),
            capture: unusable ? "unavailable" : (flags.isEmpty ? "available" : "partial"),
            flags: flags, aggregates: aggregates, records: records)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(wire), bytes.count <= Self.sidecarLimit else { return }
        let fd = openat(directory, "ci60-attribution-v1.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }; defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == geteuid(), st.st_nlink == 1, st.st_mode & 0o777 == 0o600 else { return }
        bytes.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: done), buffer.count - done)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return }; done += n
            }
        }
        #endif
    }
}

enum CIAttributionProbe {
    // Gate only. No collector allocation/directory I/O until selected work calls.
    private struct Gate: Sendable { let nonce: String; let begin: UInt64; let ready: UInt64 }
    private static let gate: Gate? = {
        #if os(macOS)
        guard let begin = rawTick() else { return nil }
        let env = ProcessInfo.processInfo.environment
        guard env["KOE_C7_KILL_CHILD"] == nil, env["KOE_C7_HEADER_CHILD"] == nil,
              let value = env["KOE_CI60_ATTRIBUTION_NONCE"], value.utf8.count == 32,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        guard let ready = rawTick() else { return nil }
        return Gate(nonce: value, begin: begin, ready: ready)
        #else
        return nil
        #endif
    }()
    private static let session: CIAttributionSession? = {
        guard let gate, let tick = rawTick() else { return nil }
        return CIAttributionSession(nonce: gate.nonce, begin: tick, gateBegin: gate.begin, gateReady: gate.ready)
    }()
    static var isEnabled: Bool { gate != nil }
    static func rawTick() -> UInt64? {
        #if os(macOS)
        let value = mach_continuous_time(); return value > 0 ? value : nil
        #else
        return nil
        #endif
    }
    private static func active() -> CIAttributionSession? {
        guard isEnabled else { return nil }
        let before = rawTick()
        guard let result = session, !result.frozen.load(ordering: .acquiring) else { return nil }
        result.overhead(before); return result
    }
    static func prepare() { _ = active() }
    static func begin(_ label: CIAttributionLabel, kind: CIAttributionKind = .sync) -> CIAttributionToken? {
        guard let s = active() else { return nil }; let before = rawTick(); defer { s.overhead(before) }
        return s.reserve(label, kind: kind, start: true)
    }
    static func reserve(_ label: CIAttributionLabel, kind: CIAttributionKind) -> CIAttributionToken? {
        guard let s = active() else { return nil }; let before = rawTick(); defer { s.overhead(before) }
        return s.reserve(label, kind: kind, start: false)
    }
    static func start(_ token: CIAttributionToken?) { guard let token else { return }; let before = rawTick(); token.session.start(token.slot); token.session.overhead(before) }
    static func finish(_ token: CIAttributionToken?) { guard let token else { return }; let before = rawTick(); token.session.finish(token.slot); token.session.overhead(before) }
    static func point(_ label: CIAttributionLabel) {
        guard let s = active() else { return }; let before = rawTick(); defer { s.overhead(before) }
        _ = s.reserve(label, kind: .point, start: true, point: true)
    }
    static func recorderReturned(_ token: CIAttributionToken?, acquired: UInt64?, stamp: UInt64?, returned: UInt64?) {
        guard let token else { return }; let before = rawTick()
        token.session.finish(token.slot, acquired: acquired, stamp: stamp, returned: returned); token.session.overhead(before)
    }
    static func arm(low: UInt64?, high: UInt64?) { guard let s = active() else { return }; let before = rawTick(); s.arm(low: low, high: high); s.overhead(before) }
    static func freeze() -> CIAttributionEdge? {
        guard isEnabled, let tick = rawTick(), let s = active() else { return nil }
        return s.cut(at: tick)
    }
    static func bind(_ edge: CIAttributionEdge?, payload: Data, outcome: String) { guard let edge else { return }; edge.session.write(edge, payload: payload, outcome: outcome) }
}
