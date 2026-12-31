#if os(macOS)
import Foundation
import Dispatch
import Darwin
import Testing
import KoeStore

private enum PR46HostSetup: Error { case helperNotBuilt, deadline }
struct PR46HostResponse: Decodable, Sendable {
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
    let closedRootRejected: Bool?
    let ownedAudioSlotReused: Bool?
}
struct PR46HostExit: Sendable {
    let status: Int32
    let reason: StoreParentReason
    let response: PR46HostResponse?
    let fixedSuccessOutput: Bool
    let emptyError: Bool
}
final class PR46HostFixture {
    let root: URL
    init() throws {
        root=FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("koe-pr46-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let marker=root.appendingPathComponent(".pr46-synthetic-only")
        try Data("pr46-synthetic-only\n".utf8).write(to:marker,options:.withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:marker.path)
    }
    // Keep the newly owned child root as private RED evidence (including a
    // fatal Foundation diagnostic). Delegator may clean it explicitly later.
    func run(_ scenario:String, isolation: isolated (any Actor)? = #isolation) async throws -> PR46HostExit {
        var repo=URL(fileURLWithPath:#filePath).deletingLastPathComponent()
        for _ in 0..<5 { repo.deleteLastPathComponent() }
        let executable=repo.appendingPathComponent(".koe-evidence/c2-pr46-r1-red/host/.build/debug/PR46Host")
        guard FileManager.default.isExecutableFile(atPath:executable.path) else { throw PR46HostSetup.helperNotBuilt }
        let launch = StoreParentLaunch(executable: executable,
            arguments: [scenario,root.path], sandbox: root, seconds: 30)
        defer { withExtendedLifetime(self) {} }
        let observation = try await StoreParentProcessSupport.run(launch)
        let stdout = observation.stdout, stderr = observation.stderr
        // Full raw failure diagnostics stay only in the owned synthetic root,
        // never rendered in assertion values/replies. A signal is actual product
        // failure; timeout/missing binary is separately a setup failure.
        try stdout.write(to:root.appendingPathComponent("host.stdout"),options:.withoutOverwriting)
        try stderr.write(to:root.appendingPathComponent("host.stderr"),options:.withoutOverwriting)
        let response=(try? Data(contentsOf:root.appendingPathComponent("result.json"))).flatMap { try? JSONDecoder().decode(PR46HostResponse.self,from:$0) }
        let receiptDirectory=repo.appendingPathComponent(".koe-evidence/c2-pr46-r1-red/root-child-receipts",isDirectory:true)
        try FileManager.default.createDirectory(at:receiptDirectory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var receipt:[String:Any] = ["scenario":scenario,"fixture_root":root.path,"owned_child_pid":observation.pid,"exit":observation.status,"termination_reason":(observation.reason == .exit ? Process.TerminationReason.exit.rawValue : Process.TerminationReason.uncaughtSignal.rawValue)]
        if let data=try? Data(contentsOf:root.appendingPathComponent("result.json")),let object=try? JSONSerialization.jsonObject(with:data) { receipt["facts"]=object }
        let receiptPath=receiptDirectory.appendingPathComponent(UUID().uuidString+".json")
        try JSONSerialization.data(withJSONObject:receipt,options:[.sortedKeys]).write(to:receiptPath,options:.withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:receiptPath.path)
        return .init(status:observation.status,reason:observation.reason,response:response,
            fixedSuccessOutput:stdout == Data("PR46_HOST_RESULT\n".utf8),emptyError:stderr.isEmpty)
    }
}
@Suite(.serialized, .storeExecutor) struct PR46ProcessRegressionTests {
    @Test(arguments:["managedCancel","managedBadFrame","managedStall","managedDisconnect"])
    func F1ManagedPartialFailureSurvivesCleansIncompletePartAndSendsNoNextRequest(scenario:String) async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run(scenario)
        let normalExit=result.status == 0 && result.reason == .exit
        #expect(normalExit)
        #expect(result.fixedSuccessOutput && result.emptyError)
        if let data=result.response {
            #expect(data.survived && data.incompleteParts == 0 && data.formalFiles == 0)
            #expect(data.sourceStarts == 1 && !data.registered)
        } else { Issue.record("F1 child did not survive to its fact report") }
    }
    @Test(arguments:["nilCancel","nilBadFrame","nilStall","nilDisconnect"])
    func F1NilPersistencePartialFailureRemainsAPositiveControl(scenario:String) async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run(scenario)
        #expect(result.status == 0 && result.reason == .exit && result.fixedSuccessOutput && result.emptyError)
        let data=try #require(result.response)
        #expect(data.survived && data.incompleteParts == 0 && data.formalFiles == 0 && data.sourceStarts == 1)
    }
    @Test func F1CompleteManagedTransferStillSurvivesTheSameHostHarness() async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run("complete")
        #expect(result.status == 0 && result.fixedSuccessOutput && result.emptyError)
        let data=try #require(result.response)
        #expect(data.survived && data.registered && data.formalFiles == 1)
    }
    @Test(arguments:["fdPublish","fdReuse"])
    func F4_M3TerminalOwnedDescriptorAndPermitLifetimesRemainBoundedIncludingShutdown(scenario:String) async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run(scenario)
        #expect(result.status == 0 && result.fixedSuccessOutput && result.emptyError)
        let data=try #require(result.response),base=try #require(data.directoryBaseline)
        #expect(data.sourceStarts == 12 && data.directorySamples.count == 12)
        // Constant bound on ONLY this fixture's audio inode, not a global FD
        // count or machine's soft limit. Allows one in-flight close and one
        // optional shared authority, never one retained authority PER item.
        #expect(data.directorySamples.allSatisfy { $0 <= base+2 })
        #expect(data.liveDirectorySamples.allSatisfy { $0 <= 2 })
        #expect((data.directoryAfterShutdown ?? Int.max) <= base+2)
        #expect((data.liveAfterShutdown ?? Int.max) <= 2)
        if scenario == "fdReuse" {
            let old=try #require(data.originalFileBaseline)
            #expect(data.originalFileSamples.allSatisfy { $0 <= old+2 })
            #expect((data.originalAfterShutdown ?? Int.max) <= old+2)
        }
    }
    @Test func F4_M3OwnedCounterAndWeakLifetimeMeasurementHaveAnIndependentARCControl() async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run("lifetimeControl")
        #expect(result.status == 0 && result.fixedSuccessOutput && result.emptyError)
        let data=try #require(result.response),base=try #require(data.directoryBaseline)
        #expect(data.directorySamples.count == 12 && data.directorySamples.allSatisfy { $0 == base+1 })
        #expect(data.liveDirectorySamples.allSatisfy { $0 == 0 })
        #expect(data.directoryAfterShutdown == base && data.liveAfterShutdown == 0)
    }
    @Test func M2ClosedLeaseRejectsInspectionEvenAfterItsAudioFDNumberIsSafelyReused() async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run("closedReusedRoot")
        #expect(result.status == 0 && result.fixedSuccessOutput && result.emptyError)
        let data=try #require(result.response)
        #expect(data.closedRootRejected == true && data.ownedAudioSlotReused == true)
        // This is a positive AFTER-release guard, not a claim to reproduce the
        // in-flight validate-return/fstatat gap. That exact gap needs a seam.
    }
    @Test func F5_M1ActualIndependentReopenRecoveryIsMarkedRecovered() async throws {
        let fixture=try PR46HostFixture(),result=try await fixture.run("publishWithoutCommit")
        #expect(result.status == 0 && result.fixedSuccessOutput && result.emptyError)
        let data=try #require(result.response),id=try #require(data.libraryID),operation=try #require(data.operationID)
        #expect(data.formalFiles == 1 && !data.registered && data.sourceStarts == 1)
        let reference=try ManagedLibraryRoot(location:fixture.root.appendingPathComponent("library"),libraryID:id)
        let library=try await KoeLibrary.open(.openExisting(reference))
        let handoff=DownloadRegistrationHandoff(library:library)
        let first=try await handoff.reconcile(),second=try await handoff.reconcile()
        #expect(first.first { $0.operationID == operation }?.recovered == true)
        #expect(second.first { $0.operationID == operation }?.recovered == true)
        #expect(try await handoff.resolution(for:operation)?.state == .registered)
        await library.close()
    }
}
#endif
