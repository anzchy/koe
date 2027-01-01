import Foundation
import Darwin
import Testing
import KoeSession
import KoeTestSupport
@testable import KoeDownload

@Suite struct DownloadDiskFaultProjectionTests {
    @Test(arguments: [(DownloadDiskFault.noSpace, DownloadStorageStage.partWrite, DownloadStorageFaultCause.insufficientSpace),
                      (.writeFailure, .partWrite, .ioFailure), (.writeAfter(1), .partWrite, .ioFailure),
                      (.syncFailure, .partSync, .ioFailure), (.publishFailure, .publication, .ioFailure)])
    func injectedP1FaultNamesItsStageAndIsMarkedInjected(fault: DownloadDiskFault, stage: DownloadStorageStage, cause: DownloadStorageFaultCause) throws {
        let root = downloadPrivateRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let recorder = DownloadStorageFaultRecorder(), raw = try SyntheticHex.decode(downloadContract().expected_hex), size = UInt32(raw.count)
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root, fault: fault, faultRecorder: recorder))
        #expect(throws: DownloadIssue.storageFailure) {
            try receiver.feed(downloadSizeFrame(size) + downloadDataFrame(raw, end: size) + downloadDoneFrame(size), at: .zero)
            _ = try receiver.finishWindow(at: .zero)
        }
        #expect(recorder.records() == [.init(attemptID: nil, stage: stage, cause: cause, injected: true)])
    }
    @Test func realPermissionRefusalOnCreateIsNotMarkedInjected() throws {
        let root = downloadPrivateRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o500])
        defer { _ = chmod(root.path, 0o700); try? FileManager.default.removeItem(at: root) }
        let recorder = DownloadStorageFaultRecorder()
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root, faultRecorder: recorder))
        #expect(throws: DownloadIssue.storageFailure) { try receiver.feed(downloadSizeFrame(73), at: .zero) }
        #expect(recorder.records() == [.init(attemptID: nil, stage: .partCreate, cause: .accessDenied, injected: false)])
    }
    @Test func onlyReliableSystemCodesBecomeASpecificCause() {
        func posix(_ code: Int32) -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: 512, userInfo: [NSUnderlyingErrorKey: posix(ENOSPC)])
        let table: [(any Error, DownloadStorageFaultCause)] = [(posix(ENOSPC), .insufficientSpace), (posix(EDQUOT), .insufficientSpace), (wrapped, .insufficientSpace),
            (posix(EACCES), .accessDenied), (posix(EROFS), .accessDenied), (posix(ENOENT), .locationUnavailable), (posix(EIO), .ioFailure),
            (DownloadIssue.storageFailure, .unclassified)]
        for (error, cause) in table { #expect(DownloadStorageFaultCause.classify(error) == cause) }
        // A refusal that is not about storage must not become a storage fault.
        let recorder = DownloadStorageFaultRecorder()
        for error in [DownloadIssue.cancelled, .staleAttempt, .reselectRequired] as [any Error] + [CancellationError()] { recorder.record(.publication, error: error) }
        #expect(recorder.records().isEmpty)
        recorder.record(.publication, error: DownloadIssue.storageFailure)
        #expect(recorder.records().map(\.cause) == [.unclassified])
    }
    @Test func publishedButUnregisteredIsNeverReportedAsNoCopy() {
        let copy = LocalCopy(location: URL(fileURLWithPath: "/synthetic"), byteCount: 1, contentDigest: "synthetic")
        let unknown = RetentionResult(status: .unknown), op = UUID(), attempt = UUID()
        func fact(_ outcome: DownloadOutcome, _ state: ManagedRegistrationState?) -> DownloadAttemptCopyFact {
            DownloadReport(download: outcome, retention: unknown, registration: state.map {
                .init(operationID: op, attemptID: attempt, state: $0, recordingID: UUID(), copyID: UUID()) }).attemptCopyFact
        }
        for state in [ManagedRegistrationState.unknown, .pendingReview, .savedPendingRegistration] {
            #expect(fact(.saved(copy), state) == .savedRegistrationUnconfirmed)
            #expect(fact(.failed(.storageFailure), state) == .completeUnpublished && fact(.cancelled, state) == .completeUnpublished)
        }
        #expect(fact(.saved(copy), .registered) == .savedRegistered && fact(.saved(copy), nil) == .savedWithoutLibrary)
        #expect(fact(.failed(.storageFailure), nil) == .noneFromThisAttempt && fact(.cancelled, nil) == .noneFromThisAttempt)
    }
}
