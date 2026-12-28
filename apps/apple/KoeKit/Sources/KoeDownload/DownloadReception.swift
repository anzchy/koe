import Foundation
import KoeProtocol

public struct DownloadTiming: Sendable {
    public let stalledAfter: Duration
    public let completionAfter: Duration
    public let progressInterval: Duration
    public init(stalledAfter: Duration = .seconds(10), completionAfter: Duration = .seconds(5), progressInterval: Duration = .milliseconds(200)) {
        self.stalledAfter = stalledAfter; self.completionAfter = completionAfter; self.progressInterval = progressInterval
    }
}

// An actor owns each instance. File data is staged in chunks; only a bounded bitmap
// (one bit per expected byte, at most 16 MiB) is resident, not a full-file buffer.
public final class DownloadReception {
    public private(set) var received: UInt64 = 0
    public private(set) var failure: DownloadIssue?
    public private(set) var completeSignal = false
    public let target: UInt64
    private let request: DownloadRequest
    private let directory: DownloadDirectory
    private let timing: DownloadTiming
    private var decoder = FrameDecoder()
    private var file: DownloadStagingFile?
    private var declared = false
    private var coverage: [UInt8] = []
    private var lastNewByte: Duration
    private var allBytesAt: Duration?
    private var saved: LocalCopy?
    private var prepared: DownloadPreparedPublication?
    private var managedFinalized = false

    public init(request: DownloadRequest, directory: DownloadDirectory, at: Duration = .zero, timing: DownloadTiming = DownloadTiming()) throws {
        guard request.entry.byteCount > 0, request.entry.byteCount <= ReceiveLimits.maximumFileBytes else { throw DownloadIssue.invalidSize }
        guard timing.stalledAfter > .zero, timing.completionAfter > .zero, timing.progressInterval >= .milliseconds(200) else { throw DownloadIssue.invalidTransfer }
        self.request = request; self.directory = directory; self.target = request.entry.byteCount
        self.timing = timing; lastNewByte = at
    }
    public var deadline: Duration? {
        guard !completeSignal else { return nil }
        return allBytesAt.map { $0 + timing.completionAfter } ?? lastNewByte + timing.stalledAfter
    }
    public var awaitingCompletion: Bool { allBytesAt != nil && !completeSignal }

    public func checkTime(at time: Duration) throws {
        if let failure { throw failure }
        guard saved == nil else { return }
        // The five seconds wait for the signal, not the later transport window end.
        // Keep validating trailing bytes until that explicit end; never publish early.
        if let deadline, time >= deadline { try reject(allBytesAt == nil ? .stalled : .completionTimeout) }
    }
    public func cancel() { if saved == nil { failure = .cancelled; file?.discard(); file = nil } }

    public func feed(_ data: Data, at time: Duration) throws {
        do {
            try checkTime(at: time)
            guard saved == nil else { throw DownloadIssue.invalidTransfer }
            for offset in stride(from: 0, to: data.count, by: 512) {
                let start = data.index(data.startIndex, offsetBy: offset)
                let end = data.index(start, offsetBy: min(512, data.count - offset))
                for frame in try decoder.append(Data(data[start..<end])) { try consume(frame, at: time) }
            }
        } catch let issue as DownloadIssue { try reject(issue) }
        catch is ProtocolFailure { try reject(.invalidTransfer) }
        catch { try reject(.storageFailure) }
    }

    public func finishWindow(at time: Duration) throws -> LocalCopy {
        do {
            try checkTime(at: time)
            if let saved { return saved }
            try decoder.finish()
            guard declared, completeSignal, received == target, let file else { throw DownloadIssue.missingCompletion }
            let copy = try file.finish(request: request)
            saved = copy
            self.file = nil
            return copy
        } catch let issue as DownloadIssue { try reject(issue) }
        catch is ProtocolFailure { try reject(.invalidTransfer) }
        catch { try reject(.storageFailure) }
    }

    // Separate observation seam; it does not publish or claim durable ownership.
    // The complete receiver/decoder checks are exactly the finishWindow checks.
    public func prepareWindow(at time: Duration) throws -> DownloadPreparedPublication {
        do {
            try checkTime(at: time)
            guard saved == nil else { throw DownloadIssue.invalidTransfer }
            if let prepared { return prepared }
            try decoder.finish()
            guard declared, completeSignal, received == target, let file else { throw DownloadIssue.missingCompletion }
            let value = try file.prepare(request: request); prepared = value
            return value
        } catch let issue as DownloadIssue { try reject(issue) }
        catch is ProtocolFailure { try reject(.invalidTransfer) }
        catch { try reject(.storageFailure) }
    }
    public func publishPrepared(_ prepared: DownloadPreparedPublication, at time: Duration,
                                observe: ((DownloadPublicationProbePhase, DownloadPreparedPublication) -> Void)? = nil) throws -> LocalCopy {
        do {
            try checkTime(at: time)
            if let saved { return saved }
            guard let file, self.prepared != nil else { throw DownloadIssue.missingCompletion }
            let copy = try file.publish(prepared, observe: observe)
            saved = copy; self.file = nil; self.prepared = nil
            return copy
        } catch let issue as DownloadIssue { try reject(issue) }
        catch { try reject(.storageFailure) }
    }

    public func publishManaged(_ material: DownloadPreparedPublication, plan: ManagedPublicationPlan,
                               permit: ManagedDownloadPermit, at time: Duration) throws -> ManagedPhysicalPublication {
        do {
            try checkTime(at: time)
            guard let file, prepared != nil, saved == nil else { throw DownloadIssue.missingCompletion }
            let physical = try file.publishManaged(material, plan: plan, permit: permit)
            saved = physical.copy; return physical
        } catch ManagedPublicationWriteFailure.physicalSaved(let physical) {
            saved = physical.copy; throw ManagedPublicationWriteFailure.physicalSaved(physical)
        } catch let issue as DownloadIssue { try reject(issue) }
        catch { try reject(.storageFailure) }
    }
    public func finalizeManaged(_ material: DownloadPreparedPublication, plan: ManagedPublicationPlan, permit: ManagedDownloadPermit) throws {
        guard saved != nil else { throw DownloadIssue.stateUnknown }
        if managedFinalized { return }
        guard let file else { throw DownloadIssue.stateUnknown }
        try file.finalizeManaged(material, plan: plan, permit: permit)
        self.file = nil; prepared = nil; managedFinalized = true
    }

    private func consume(_ frame: Frame, at time: Duration) throws {
        let bytes = Array(frame.body)
        guard !completeSignal else { throw DownloadIssue.invalidTransfer }
        switch frame.command {
        case 0x0245:
            guard bytes.count == 4, !declared else { throw DownloadIssue.invalidTransfer }
            let size = UInt64(DownloadOgg.u32(bytes))
            guard size == target, size > 0, size <= ReceiveLimits.maximumFileBytes else { throw DownloadIssue.invalidSize }
            file = try DownloadStagingFile(directory: directory)
            coverage = [UInt8](repeating: 0, count: (Int(size) + 7) / 8)
            declared = true
        case 0x0345:
            guard declared, bytes.count > 4, let file else { throw DownloadIssue.invalidTransfer }
            let end = UInt64(DownloadOgg.u32(bytes)), count = UInt64(bytes.count - 4)
            guard end >= count, end <= target else { throw DownloadIssue.invalidTransfer }
            let start = end - count
            let chunk = Array(bytes.dropFirst(4))
            let old = Array(try file.read(offset: start, count: chunk.count))
            var gained: UInt64 = 0
            for (offset, byte) in chunk.enumerated() {
                let position = Int(start) + offset
                if coverage[position / 8] & (1 << (position % 8)) != 0 {
                    guard offset < old.count, old[offset] == byte else { throw DownloadIssue.invalidTransfer }
                } else { gained += 1 }
            }
            if gained > 0 { try file.write(offset: start, data: Data(chunk)) }
            for offset in chunk.indices { let position = Int(start) + offset; coverage[position / 8] |= 1 << (position % 8) }
            if gained > 0 {
                received += gained; lastNewByte = time
                if received == target { allBytesAt = time }
            }
        case 0x0445:
            guard bytes.count == 4, declared, UInt64(DownloadOgg.u32(bytes)) == target, received == target else { throw DownloadIssue.invalidTransfer }
            completeSignal = true
        default: throw DownloadIssue.invalidTransfer
        }
    }
    private func reject(_ issue: DownloadIssue) throws -> Never {
        if failure == nil { failure = issue; file?.discard(); file = nil }
        throw failure ?? issue
    }
}
