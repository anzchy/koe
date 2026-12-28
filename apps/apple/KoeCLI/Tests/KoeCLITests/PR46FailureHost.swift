#if os(macOS) && PR46_HOST
import Foundation
import CryptoKit
import Darwin
@testable import KoeStore
import KoeDownload
import KoeProtocol

private struct PR46HostResult: Codable {
    let version: Int
    let survived: Bool
    let sourceStarts: Int
    let incompleteParts: Int
    let formalFiles: Int
    let registered: Bool
    let libraryID: LibraryID?
    let operationID: OperationID?
    let directoryBaseline: Int?
    let directorySamples: [Int]
    let originalFileBaseline: Int?
    let originalFileSamples: [Int]
    let liveDirectorySamples: [Int]
    let directoryAfterShutdown: Int?
    let originalAfterShutdown: Int?
    let liveAfterShutdown: Int?
    var closedRootRejected: Bool? = nil
    var ownedAudioSlotReused: Bool? = nil
}
private final class PR46WeakDirectory {
    weak var value: ManagedPublicationDirectory?
    init(_ value: ManagedPublicationDirectory) { self.value=value }
}
private final class PR46Lifetimes: @unchecked Sendable {
    private let lock=NSLock()
    private var refs:[PR46WeakDirectory]=[]
    func add(_ value: ManagedPublicationDirectory) { lock.lock();refs.append(PR46WeakDirectory(value));lock.unlock() }
    func count() -> Int { lock.lock();defer { lock.unlock() };return refs.filter { $0.value != nil }.count }
}
private struct PR46TrackedPolicy: ManagedDownloadPolicy {
    let base: DownloadRegistrationPolicy
    let lifetimes: PR46Lifetimes
    func begin(_ c: ManagedDownloadContext) async throws -> ManagedDownloadPermit { let p=try await base.begin(c);lifetimes.add(p.directory);return p }
    func validateRequest(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit) async throws { try await base.validateRequest(c,permit:permit) }
    func prepare(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,material:DownloadPreparedPublication) async throws -> ManagedPublicationPlan { try await base.prepare(c,permit:permit,material:material) }
    func validatePublication(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws { try await base.validatePublication(c,permit:permit,plan:plan) }
    func commit(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan,copy:LocalCopy) async throws -> ManagedRegistrationAcknowledgement { try await base.commit(c,permit:permit,plan:plan,copy:copy) }
    func lookup(_ c: ManagedDownloadContext,permit:ManagedDownloadPermit,plan:ManagedPublicationPlan) async throws -> ManagedRegistrationAcknowledgement { try await base.lookup(c,permit:permit,plan:plan) }
}
private actor PR46Step {
    let ready=AsyncStream<Void>.makeStream()
    private var pending:CheckedContinuation<Void,Never>?
    func pause() async { await withCheckedContinuation { pending=$0;ready.continuation.yield(()) } }
    func release() { pending?.resume();pending=nil }
}
private func pr46OwnedFDs(_ path: URL) throws -> Int {
    var expected=stat()
    guard lstat(path.path,&expected) == 0 else { throw PR46SetupFailure.invalidFixture }
    // Count ONLY descriptors referring to THIS newly owned audio directory or
    // original inode. No global FD threshold/soft-limit mutation/foreign close.
    return try FileManager.default.contentsOfDirectory(atPath:"/dev/fd").compactMap(Int32.init).filter { fd in
        var info=stat();return fstat(fd,&info) == 0 && info.st_dev == expected.st_dev && info.st_ino == expected.st_ino && (info.st_mode & S_IFMT) == (expected.st_mode & S_IFMT)
    }.count
}
private func pr46Files(_ fixture: PR46Fixture) throws -> (Int,Int) {
    let names=try FileManager.default.contentsOfDirectory(atPath:fixture.audio.path)
    return (names.filter { $0.hasPrefix(".partial-") }.count,names.filter { $0.hasSuffix(".ogg") }.count)
}
private func pr46HostRoot(_ args:[String]) throws -> URL {
    guard args.count == 2,args[1].hasPrefix("/") else { throw PR46SetupFailure.invalidFixture }
    let root=URL(fileURLWithPath:args[1],isDirectory:true)
    let tmp=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
    guard root.path == root.resolvingSymlinksInPath().path,root.path.hasPrefix(tmp+"/"),root.lastPathComponent.hasPrefix("koe-pr46-") else { throw PR46SetupFailure.invalidFixture }
    var info=stat();guard lstat(root.path,&info) == 0,info.st_mode&S_IFMT == S_IFDIR,info.st_uid == geteuid(),info.st_mode&0o777 == 0o700 else { throw PR46SetupFailure.invalidFixture }
    guard Set(try FileManager.default.contentsOfDirectory(atPath:root.path)) == Set([".pr46-synthetic-only"]) else { throw PR46SetupFailure.invalidFixture }
    let marker=root.appendingPathComponent(".pr46-synthetic-only")
    let fd=Darwin.open(marker.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
    guard fd >= 0 else { throw PR46SetupFailure.invalidFixture }
    let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer { try? file.close() }
    guard fstat(fd,&info) == 0,info.st_mode&S_IFMT == S_IFREG,info.st_nlink == 1,info.st_uid == geteuid(),info.st_mode&0o777 == 0o600,
          try file.read(upToCount:128) == Data("pr46-synthetic-only\n".utf8) else { throw PR46SetupFailure.invalidFixture }
    return root
}
@main struct PR46FailureHost {
    static func main() async {
        do {
            let args=Array(CommandLine.arguments.dropFirst()),root=try pr46HostRoot(args),scenario=args[0]
            guard ["managedCancel","managedBadFrame","managedStall","managedDisconnect","nilCancel","nilBadFrame","nilStall","nilDisconnect","complete","publishWithoutCommit","fdPublish","fdReuse","lifetimeControl","closedReusedRoot"].contains(scenario) else { throw PR46SetupFailure.invalidFixture }
            let result:PR46HostResult
            if scenario == "closedReusedRoot" { result=try await closedReusedRoot(root) }
            else if scenario.hasPrefix("fd") || scenario == "lifetimeControl" { result=try await descriptors(root,scenario:scenario) }
            else { result=try await transfer(root,scenario:scenario) }
            try JSONEncoder().encode(result).write(to:root.appendingPathComponent("result.json"),options:.withoutOverwriting)
            FileHandle.standardOutput.write(Data("PR46_HOST_RESULT\n".utf8))
        } catch { FileHandle.standardError.write(Data("PR46_HOST_SETUP_FAILED\n".utf8));exit(70) }
    }
    private static func transfer(_ root:URL,scenario:String) async throws -> PR46HostResult {
        let fixture=try await PR46Fixture.make(parent:root),base=fixture.policy(),source=fixture.source(automatic:false),clock=PR46Clock()
        let managed = !scenario.hasPrefix("nil")
        let policy:(any ManagedDownloadPolicy)?
        if !managed { policy=nil }
        else if scenario == "publishWithoutCommit" { policy=PR46NoCommit(base:base) }
        else { policy=base }
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),clock:clock,managedPolicy:policy)
        let id=try await queue.enqueue(fixture.request());_ = try await queue.enqueue(fixture.request(1))
        let progress=await queue.events(for:id),finished=await queue.events(for:id)
        try await queue.start();guard let attempt=await source.attempts().first else { throw PR46SetupFailure.incompleteControl }
        if scenario == "complete" || scenario == "publishWithoutCommit" {
            await source.send(try pr46Wire(fixture.bytes),attempt:attempt);await source.windowEnd(attempt)
        } else {
            let partial=try Frame(command:0x0245,body:pr46U32(73)).encoded()+Frame(command:0x0345,body:pr46U32(1)+Data(fixture.bytes.prefix(1))).encoded()
            await source.send(partial,attempt:attempt);try await pr46WaitBytes(progress,target:1)
            if scenario.hasSuffix("Cancel") { await queue.cancelRemaining() }
            else if scenario.hasSuffix("BadFrame") {
                var bad=try Frame(command:0x0345,body:pr46U32(2)+Data([fixture.bytes[1]])).encoded();bad[bad.count-1]^=1
                await source.send(bad,attempt:attempt)
            } else if scenario.hasSuffix("Stall") { await clock.advance(.seconds(20));await queue.checkDeadline() }
            else { await source.disconnect(attempt) }
        }
        let report=try await pr46Report(finished)
        let starts=await source.attempts().count
        // The second selected entry may begin after a complete success only.
        // Stop it explicitly without ever feeding media; partial cases MUST
        // already be paused and never issue a second request.
        await queue.shutdown()
        let (parts,formal)=try pr46Files(fixture),intent=await base.observation(for:attempt)?.intent
        await fixture.library.close()
        return .init(version:1,survived:true,sourceStarts:starts,incompleteParts:parts,formalFiles:formal,
            registered:report.registration?.state == .registered,libraryID:fixture.reference.libraryID,operationID:intent?.operationID,
            directoryBaseline:nil,directorySamples:[],originalFileBaseline:nil,originalFileSamples:[],liveDirectorySamples:[],directoryAfterShutdown:nil,originalAfterShutdown:nil,liveAfterShutdown:nil)
    }
    private static func closedReusedRoot(_ root:URL) async throws -> PR46HostResult {
        let fixture=try await PR46Fixture.make(parent:root,count:1),source=fixture.source()
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio))
        let id=try await queue.enqueue(fixture.request()),events=await queue.events(for:id)
        try await queue.start();let report=try await pr46Report(events);await queue.shutdown()
        guard case .saved(let local)=report.download else { throw PR46SetupFailure.incompleteControl }
        let copy=LibraryCopy(id:CopyID(),relativePath:try ManagedRelativePath("audio/"+local.location.lastPathComponent),byteCount:73,sha256:local.contentDigest,evidence:.p1StrictOgg)
        await fixture.library.close()
        let (lease,_)=try LibraryRootLease.acquire(.openExisting(fixture.reference))
        let inspected=try lease.inspect(copy),slot=lease.audioFD
        let sentinel=root.appendingPathComponent("owned-sentinel-audio",isDirectory:true)
        try FileManager.default.createDirectory(at:sentinel,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        try fixture.bytes.write(to:sentinel.appendingPathComponent(local.location.lastPathComponent),options:.withoutOverwriting)
        lease.release()
        var owned:[Int32]=[],reused=false
        defer { for fd in owned { Darwin.close(fd) } }
        for _ in 0..<64 {
            let fd=Darwin.open(sentinel.path,O_RDONLY|O_DIRECTORY|O_CLOEXEC)
            guard fd >= 0 else { throw PR46SetupFailure.incompleteControl };owned.append(fd)
            if fd == slot { reused=true;break }
            if fd>slot { break }
        }
        guard reused else { throw PR46SetupFailure.incompleteControl }
        var closed=false
        do { try inspected.validate() } catch StoreIssue.closed { closed=true } catch {}
        return .init(version:1,survived:true,sourceStarts:1,incompleteParts:0,formalFiles:1,registered:false,libraryID:fixture.reference.libraryID,operationID:nil,
            directoryBaseline:nil,directorySamples:[],originalFileBaseline:nil,originalFileSamples:[],liveDirectorySamples:[],directoryAfterShutdown:nil,originalAfterShutdown:nil,liveAfterShutdown:nil,
            closedRootRejected:closed,ownedAudioSlotReused:reused)
    }
    private static func descriptors(_ root:URL,scenario:String) async throws -> PR46HostResult {
        let reused=scenario == "fdReuse",fixture=try await PR46Fixture.make(parent:root,count:reused ? 1 : 12,force:reused)
        var original:URL?
        if reused {
            let source=fixture.source(),seed=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio))
            let id=try await seed.enqueue(fixture.request()),events=await seed.events(for:id)
            try await seed.start();let report=try await pr46Report(events);await seed.shutdown()
            guard case .saved(let copy)=report.download else { throw PR46SetupFailure.incompleteControl };original=copy.location
            let entry=fixture.choices[0].entry
            let registration=CompleteCopyRegistration(operationID:OperationID(),attemptID:AttemptID(),recordingID:RecordingID(),
                source:.init(id:SourceID(),verifiedSerial:"SYNTHETIC-PR46",originalName:entry.originalName,recordedTime:entry.recordedTime,byteCount:73),
                copy:.init(id:CopyID(),relativePath:try ManagedRelativePath("audio/"+copy.location.lastPathComponent),byteCount:73,sha256:copy.contentDigest,evidence:.p1StrictOgg))
            _ = try await fixture.library.registerCompleteCopy(registration)
        }
        let baseline=try pr46OwnedFDs(fixture.audio),oldBaseline=try original.map(pr46OwnedFDs),lives=PR46Lifetimes()
        if scenario == "lifetimeControl" {
            var samples:[Int]=[],weak:[Int]=[]
            for _ in 0..<12 {
                do { let value=try ManagedPublicationDirectory(existing:fixture.audio,validateIdentity:{});lives.add(value);withExtendedLifetime(value) { samples.append((try? pr46OwnedFDs(fixture.audio)) ?? -1) } }
                weak.append(lives.count())
            }
            let after=try pr46OwnedFDs(fixture.audio);await fixture.library.close()
            return .init(version:1,survived:true,sourceStarts:0,incompleteParts:0,formalFiles:0,registered:false,libraryID:fixture.reference.libraryID,operationID:nil,
                directoryBaseline:baseline,directorySamples:samples,originalFileBaseline:nil,originalFileSamples:[],liveDirectorySamples:weak,directoryAfterShutdown:after,originalAfterShutdown:nil,liveAfterShutdown:lives.count())
        }
        let base=fixture.policy(),tracked=PR46TrackedPolicy(base:base,lifetimes:lives),source=fixture.source(),step=PR46Step()
        let probe=DownloadPublicationProbe(asynchronous:{ phase,_ in if phase == .queueSettled { await step.pause() } })
        let queue=DownloadQueue(source:source,directory:try DownloadDirectory(root:fixture.audio),publicationProbe:probe,managedPolicy:tracked)
        for i in 0..<12 { _ = try await queue.enqueue(fixture.request(reused ? 0 : i)) }
        let arrivals=await step.ready.stream;try await queue.start()
        var samples:[Int]=[],fileSamples:[Int]=[],weak:[Int]=[]
        for await _ in arrivals {
            samples.append(try pr46OwnedFDs(fixture.audio));fileSamples.append(try original.map(pr46OwnedFDs) ?? 0);weak.append(lives.count())
            await step.release();if samples.count == 12 { break }
        }
        await queue.shutdown()
        let after=try pr46OwnedFDs(fixture.audio),fileAfter=try original.map(pr46OwnedFDs)
        let count=await source.attempts().count,snapshot=await queue.snapshot()
        var confirmed=true
        for item in snapshot.items { if await queue.managedRegistration(for:item.id)?.permitsContinuation != true { confirmed=false } }
        guard snapshot.completedCount == 12,confirmed else { throw PR46SetupFailure.incompleteControl }
        let (parts,formal)=try pr46Files(fixture)
        await fixture.library.close()
        return .init(version:1,survived:true,sourceStarts:count,incompleteParts:parts,formalFiles:formal,registered:confirmed,libraryID:fixture.reference.libraryID,operationID:nil,
            directoryBaseline:baseline,directorySamples:samples,originalFileBaseline:oldBaseline,originalFileSamples:fileSamples,liveDirectorySamples:weak,directoryAfterShutdown:after,originalAfterShutdown:fileAfter,liveAfterShutdown:lives.count())
    }
}
#endif
