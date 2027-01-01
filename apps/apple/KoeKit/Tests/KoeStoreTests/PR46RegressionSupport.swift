#if os(macOS)
import Foundation
import CryptoKit
import Darwin
import KoeDownload
import KoeSession
import KoeProtocol
@testable import KoeStore

// Test-only independent synthetic inputs and controllable protocol adapters.
// All business behavior runs through actual Queue/FileStore/Store implementation.
enum PR46SetupFailure: Error { case invalidFixture, incompleteControl, deadline }
struct PR46Deadline: Error {}
func pr46Bounded<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: body)
        group.addTask { try await ContinuousClock().sleep(for: .seconds(8)); throw PR46Deadline() }
        defer { group.cancelAll() }; guard let value = try await group.next() else { throw PR46Deadline() }; return value
    }
}
struct PR46Gate: Sendable {
    let entered = AsyncStream<Void>.makeStream(), released = AsyncStream<Void>.makeStream()
    func hold() async { entered.continuation.yield(()); for await _ in released.stream { break } }
    func ready() async { for await _ in entered.stream { break } }
    func open() { released.continuation.yield(()); released.continuation.finish() }
}
struct PR46TrafficSnapshot: Codable, Equatable, Sendable {
    let total: [String:Int]
    let afterBegin: [String:Int]
    let afterCancel: [String:Int]
    var postBeginTotal: Int { afterBegin.values.reduce(0,+) }
    var postCancelTotal: Int { afterCancel.values.reduce(0,+) }
}
actor PR46Traffic {
    private var begun = false, cancelled = false, unavailable = false
    private var totals: [String:Int] = [:], post: [String:Int] = [:], cancel: [String:Int] = [:]
    func request(_ name: String) throws {
        totals[name, default:0] += 1
        if begun { post[name, default:0] += 1 }
        if cancelled { cancel[name, default:0] += 1 }
        if unavailable { throw SessionFailure.unavailable }
    }
    func begin() { totals["source.begin",default:0] += 1; begun = true }
    func cancelObserved() { cancelled = true }
    func disconnect() { unavailable = true }
    func reconnect() { unavailable = false }
    func snapshot() -> PR46TrafficSnapshot { .init(total: totals, afterBegin: post, afterCancel: cancel) }
}
actor PR46Sessions: SessionProviding {
    let context: SessionContext
    let traffic: PR46Traffic
    init(_ context: SessionContext, traffic: PR46Traffic) { self.context = context; self.traffic = traffic }
    func currentSession() async throws -> SessionContext { try await traffic.request("session.current"); return context }
    func verify(_ expected: SessionContext) async throws {
        try await traffic.request("session.verify"); guard expected == context else { throw SessionFailure.staleSession }
    }
}
struct PR46ListWire: ListingAdapter {
    let entries: [RecordingEntry]
    let traffic: PR46Traffic
    func independentCount(_ request: ListingRequest) async throws -> ListingCountReply {
        try await traffic.request("list.count"); return .init(request: request, count: entries.count)
    }
    func window(_ request: ListingWindowRequest) async throws -> ListingWindowReply {
        try await traffic.request("list.window")
        let text: String = request.range.map { index -> String in
            let entry = entries[index-1]; return "\(index),\(entry.originalName),\(entry.recordedTime),\(entry.byteCount);"
        }.joined()
        return .init(request: request, notifications: [try Frame(command:0x0043,body:Data(text.utf8)).encoded()])
    }
}
actor PR46Clock: DownloadClock {
    private var value: Duration = .zero
    private var waiters: [UUID: CheckedContinuation<Void,any Error>] = [:]
    func elapsed() -> Duration { value }
    func advance(_ next: Duration) { value = next }
    func sleep(until deadline: Duration) async throws {
        let id=UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void,any Error>) in
                if Task.isCancelled { waiter.resume(throwing:CancellationError()) }
                else { waiters[id]=waiter }
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func cancel(_ id: UUID) { waiters.removeValue(forKey:id)?.resume(throwing:CancellationError()) }
}
func pr46Container() throws -> Data {
    // One fresh synthetic page, NOT playable audio. Shared CRC and Ogg validator
    // establish the fixture; no private/old media or independent parser.
    var page = [UInt8](repeating:0,count:27)
    page.replaceSubrange(0..<4,with:Array("OggS".utf8));page[5]=6;page[14]=42;page[26]=1
    page += [45] + [UInt8](repeating:65,count:45)
    let checksum=DownloadOgg.pageChecksum(page)
    for i in 0..<4 { page[22+i]=UInt8(truncatingIfNeeded:checksum >> (i*8)) }
    let data=Data(page);try DownloadOgg.validate(data);return data
}
func pr46U32(_ n: UInt32) -> Data { Data((0..<4).map { UInt8(truncatingIfNeeded:n >> ($0*8)) }) }
func pr46Wire(_ bytes: Data) throws -> Data {
    let size=UInt32(bytes.count)
    return try Frame(command:0x0245,body:pr46U32(size)).encoded()+Frame(command:0x0345,body:pr46U32(size)+bytes).encoded()+Frame(command:0x0445,body:pr46U32(size)).encoded()
}
actor PR46Source: DownloadSource {
    let bytes: Data
    let traffic: PR46Traffic
    let automatic: Bool
    private var tokens: [UUID]=[]
    private var channels: [UUID:AsyncThrowingStream<DownloadInput,any Error>.Continuation]=[:]
    init(bytes: Data, traffic: PR46Traffic, automatic: Bool = true) { self.bytes=bytes;self.traffic=traffic;self.automatic=automatic }
    func verify(_ request: DownloadRequest) async throws -> DownloadVerification { try await traffic.request("source.verify");return .unchanged }
    func begin(_ request: DownloadRequest, attempt: UUID) async throws -> DownloadTransferStart {
        await traffic.begin(); tokens.append(attempt)
        let pair=AsyncThrowingStream<DownloadInput,any Error>.makeStream();channels[attempt]=pair.continuation
        if automatic { pair.continuation.yield(.bytes(attempt:attempt,try pr46Wire(bytes)));pair.continuation.yield(.windowEnded(attempt:attempt)) }
        return .init(outcome:.sent,input:pair.stream)
    }
    func end(attempt: UUID) { channels.removeValue(forKey:attempt)?.finish() }
    func attempts() -> [UUID] { tokens }
    func send(_ wire: Data, attempt: UUID) { channels[attempt]?.yield(.bytes(attempt:attempt,wire)) }
    func windowEnd(_ attempt: UUID) { channels[attempt]?.yield(.windowEnded(attempt:attempt)) }
    func disconnect(_ attempt: UUID) { channels[attempt]?.finish(throwing:DownloadIssue.invalidTransfer) }
}
final class PR46Fixture: Sendable {
    let parent: URL
    let reference: ManagedLibraryRoot
    let library: KoeLibrary
    let bytes: Data
    let traffic: PR46Traffic
    let sessions: PR46Sessions
    let listing: RecordingListing
    let choices: [ListingSelection]
    private init(parent: URL, reference: ManagedLibraryRoot, library: KoeLibrary, bytes: Data,
                 traffic: PR46Traffic, sessions: PR46Sessions, listing: RecordingListing, choices: [ListingSelection]) {
        self.parent=parent;self.reference=reference;self.library=library;self.bytes=bytes
        self.traffic=traffic;self.sessions=sessions;self.listing=listing;self.choices=choices
    }
    static func make(parent: URL? = nil, count: Int = 2, force: Bool = false, inventory: [CandidateCopy] = []) async throws -> PR46Fixture {
        let root=parent ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-pr46-"+UUID().uuidString,isDirectory:true)
        if parent == nil { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]) }
        let reference=try ManagedLibraryRoot(location:root.appendingPathComponent("library"),libraryID:LibraryID())
        let library=try await KoeLibrary.open(.createNew(reference)), bytes=try pr46Container(), traffic=PR46Traffic()
        let context=SessionContext(generation:UUID(),identity:.verifiedSerial("SYNTHETIC-PR46"),firmware:.init(advertisementVersion:"0.2.5",deviceInformationVersion:"0.2.5"))
        let sessions=PR46Sessions(context,traffic:traffic)
        let entries=(1...count).map { RecordingEntry(index:String($0),originalName:"synthetic-pr46-\($0)",recordedTime:"20260101000000",byteCount:UInt64(bytes.count)) }
        let listing=RecordingListing(sessions:sessions,adapter:PR46ListWire(entries:entries,traffic:traffic),inventory:SuppliedCandidateInventory(inventory))
        let read=try await listing.refresh();guard read.isDownloadReady else { throw PR46SetupFailure.incompleteControl }
        var choices:[ListingSelection]=[]
        for entry in entries { choices.append(try await listing.prepareSelection(entry,forceDownload:force)) }
        return PR46Fixture(parent:root,reference:reference,library:library,bytes:bytes,traffic:traffic,sessions:sessions,listing:listing,choices:choices)
    }
    func request(_ index: Int = 0) -> DownloadRequest {
        let value=choices[index];return .init(session:value.session,entry:value.entry,candidate:value.candidate,forceDownload:value.forceDownload)
    }
    func policy(observer: ManagedPublicationObserver? = nil) -> DownloadRegistrationPolicy {
        DownloadRegistrationPolicy(library:library,selections:choices,sessions:sessions,lists:listing,observer:observer)
    }
    func source(automatic: Bool = true) -> PR46Source { PR46Source(bytes:bytes,traffic:traffic,automatic:automatic) }
    var audio: URL { LibraryLayout(root:reference).audioDirectory }
    func intent(_ label: String = "inactive") -> DownloadRegistrationIntent {
        .init(libraryID:reference.libraryID,operationID:OperationID(),attemptID:AttemptID(),batchID:BatchID(),itemID:ItemID(),recordingID:RecordingID(),
              source:.init(id:SourceID(),verifiedSerial:"SYNTHETIC-PR46",originalName:"synthetic-"+label,recordedTime:"20260101000000",byteCount:UInt64(bytes.count)),
              selection:.init(sessionGeneration:UUID(),selectionID:UUID(),independentCount:1,observedCount:1,matchingTargets:1),mode:.ordinary)
    }
    func cleanup() async { await library.close();try? FileManager.default.removeItem(at:parent) }
}
func pr46Report(_ stream: AsyncThrowingStream<DownloadEvent,any Error>) async throws -> DownloadReport {
    try await pr46Bounded { for try await event in stream { if case .finished(let report)=event { return report } };throw PR46SetupFailure.incompleteControl }
}
func pr46WaitBytes(_ stream: AsyncThrowingStream<DownloadEvent,any Error>, target: UInt64) async throws {
    try await pr46Bounded { for try await event in stream { if case .effectiveBytes(let size,_)=event,size == target { return } };throw PR46SetupFailure.incompleteControl }
}
struct PR46NoCommit: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { try await base.begin(c) }
    func validateRequest(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit) async throws { try await base.validateRequest(c,permit:permit) }
    func prepare(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,material:DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c,permit:permit,material:material) }
    func validatePublication(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws { try await base.validatePublication(c,permit:permit,plan:plan) }
    func commit(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan,copy:LocalCopy) async throws -> ManagedRegistrationAcknowledgement { throw StoreIssue.storageUnavailable }
    func lookup(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c,permit:permit,plan:plan) }
}
#endif

#if os(macOS)
func pr46RecordTraffic(_ label:String,_ value:PR46TrafficSnapshot) throws {
    var repo=URL(fileURLWithPath:#filePath).deletingLastPathComponent()
    for _ in 0..<5 { repo.deleteLastPathComponent() }
    let directory=repo.appendingPathComponent(".koe-evidence/c2-pr46-r1-red/root-traffic-receipts",isDirectory:true)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    let path=directory.appendingPathComponent(label+"-"+UUID().uuidString+".json")
    try JSONEncoder().encode(value).write(to:path,options:.withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
}
#endif
