import Foundation

public enum DownloadItemState: Equatable, Sendable {
    case waiting, connecting, receiving, awaitingCompletion, awaitingWindowEnd, validating, saved, failed, cancelled, skipped
}
public enum DownloadBatchState: Equatable, Sendable { case idle, running, paused, completed, partial, cancelled }
public struct DownloadItemRecord: Sendable {
    public let id: UUID
    public let request: DownloadRequest
    public internal(set) var state: DownloadItemState = .waiting
    public internal(set) var received: UInt64 = 0
    public internal(set) var failureHistory = 0
}
public struct DownloadBatchSnapshot: Sendable {
    public let items: [DownloadItemRecord]
    public let receivedBytes: UInt64
    public let targetBytes: UInt64
    public let completedCount: Int
    public let failureHistory: Int
    public let unresolvedFailures: Int
    public let skippedCount: Int
    public let cancelledCount: Int
    public internal(set) var state: DownloadBatchState
    public var fraction: Double? { targetBytes == 0 ? nil : Double(receivedBytes) / Double(targetBytes) }
}
public struct DownloadBatchLedger: Sendable {
    public private(set) var items: [DownloadItemRecord] = []
    public init() {}
    @discardableResult public mutating func append(_ request: DownloadRequest) throws -> UUID {
        guard request.entry.byteCount > 0, request.entry.byteCount <= 128 * 1024 * 1024 else { throw DownloadIssue.invalidSize }
        var sum = request.entry.byteCount
        for item in items {
            let next = sum.addingReportingOverflow(item.request.entry.byteCount)
            guard !next.overflow else { throw DownloadIssue.invalidSize }
            sum = next.partialValue
        }
        let id = UUID(); items.append(DownloadItemRecord(id: id, request: request)); return id
    }
    public mutating func update(_ id: UUID, state: DownloadItemState? = nil, received: UInt64? = nil) throws {
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw DownloadIssue.stateUnknown }
        if let received { guard received <= items[index].request.entry.byteCount else { throw DownloadIssue.invalidTransfer }; items[index].received = received }
        if let state {
            if state == .failed && items[index].state != .failed { items[index].failureHistory += 1 }
            items[index].state = state
        }
    }
    public mutating func retry(_ id: UUID) throws {
        guard items.first(where: { $0.id == id })?.state == .failed else { throw DownloadIssue.stateUnknown }
        try update(id, state: .waiting, received: 0)
    }
    public mutating func skip(_ id: UUID) throws {
        guard items.first(where: { $0.id == id })?.state == .failed else { throw DownloadIssue.stateUnknown }
        try update(id, state: .skipped, received: 0)
    }
    public mutating func cancel(_ id: UUID) throws {
        guard let item = items.first(where: { $0.id == id }), item.state != .saved else { throw DownloadIssue.stateUnknown }
        try update(id, state: .cancelled, received: 0)
    }
    public mutating func reorderWaiting(_ ids: [UUID]) throws {
        let waiting = items.filter { $0.state == .waiting }
        guard ids.count == waiting.count, Set(ids) == Set(waiting.map(\.id)) else { throw DownloadIssue.invalidOrder }
        let ordered = ids.compactMap { id in waiting.first { $0.id == id } }
        var iterator = ordered.makeIterator()
        var replaced: [DownloadItemRecord] = []
        for item in items {
            if item.state == .waiting {
                guard let next = iterator.next() else { throw DownloadIssue.invalidOrder }
                replaced.append(next)
            } else { replaced.append(item) }
        }
        items = replaced
    }
    public var snapshot: DownloadBatchSnapshot {
        let included = items.filter { $0.state != .cancelled && $0.state != .skipped }
        let complete = items.filter { $0.state == .saved }.count
        let failed = items.filter { $0.state == .failed }.count
        let skipped = items.filter { $0.state == .skipped }.count
        let cancelled = items.filter { $0.state == .cancelled }.count
        let active = items.contains { ![.saved, .failed, .skipped, .cancelled].contains($0.state) }
        let state: DownloadBatchState
        if items.isEmpty { state = .idle }
        else if failed > 0 { state = .paused }
        else if active { state = .running }
        else if skipped > 0 { state = .partial }
        else if cancelled > 0 { state = .cancelled }
        else { state = .completed }
        return DownloadBatchSnapshot(items: items,
            receivedBytes: included.reduce(0) { $0 + $1.received },
            targetBytes: included.reduce(0) { $0 + $1.request.entry.byteCount },
            completedCount: complete, failureHistory: items.reduce(0) { $0 + $1.failureHistory },
            unresolvedFailures: failed, skippedCount: skipped, cancelledCount: cancelled, state: state)
    }
}
