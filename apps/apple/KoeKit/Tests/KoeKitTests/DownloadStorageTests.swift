import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport

func downloadSave(_ root: URL, request: DownloadRequest? = nil, fault: DownloadDiskFault = .none, bytes: Data? = nil) throws -> LocalCopy {
    let raw = try bytes ?? SyntheticHex.decode(downloadContract().expected_hex)
    let receiver = try DownloadReception(request: request ?? downloadRequest(), directory: DownloadDirectory(root: root, fault: fault))
    try receiver.feed(downloadSizeFrame(UInt32(raw.count)) + downloadDataFrame(raw, end: UInt32(raw.count)) + downloadDoneFrame(UInt32(raw.count)), at: .zero)
    return try receiver.finishWindow(at: .zero)
}
func downloadCandidate(_ copy: LocalCopy, state: CandidateState = .verified, source: IdentityEvidence = .verifiedSerial("synthetic-card")) -> CandidateCopy {
    CandidateCopy(sourceIdentity: source, location: copy.location, entry: downloadRequest().entry, state: state, contentDigest: "stale-synthetic-digest")
}

@Suite struct DownloadStorageTests {
    @Test func multipleCandidatesAreAllRecheckedBeforeDuplicateCleanup() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try downloadSave(root), second = try downloadSave(root)
        let candidates = [downloadCandidate(first), downloadCandidate(second)]
        let reused = try downloadSave(root, request: downloadRequest(candidate: .ambiguous(candidates), force: true))
        #expect(reused.location == first.location || reused.location == second.location)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
    }

    @Test(arguments: [DownloadDiskFault.noSpace, .writeFailure, .syncFailure, .publishFailure])
    func diskFaultsLeaveExistingCopiesAndNoNewFormalFile(fault: DownloadDiskFault) throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try downloadSave(root)
        let before = try Data(contentsOf: first.location)
        #expect(throws: DownloadIssue.storageFailure) { try downloadSave(root, fault: fault) }
        #expect(try Data(contentsOf: first.location) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)
    }

    @Test(arguments: [CandidateState.missing, .damaged])
    func staleCandidateCannotCauseTheOnlyNewCopyToBeRemoved(state: CandidateState) throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try downloadSave(root)
        let candidate = downloadCandidate(first) // formerly verified, disk changes afterwards
        if state == .missing { try FileManager.default.removeItem(at: first.location) }
        else { try Data("broken-synthetic".utf8).write(to: first.location) }
        let saved = try downloadSave(root, request: downloadRequest(candidate: .candidate(candidate), force: true))
        #expect(saved.location != first.location)
        #expect(try Data(contentsOf: saved.location) == SyntheticHex.decode(downloadContract().expected_hex))
    }

    @Test func otherCardAndUnknownCandidatePathsAreNotDeduplicated() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try downloadSave(root)
        let foreign = downloadCandidate(first, source: .verifiedSerial("other-synthetic-card"))
        let saved = try downloadSave(root, request: downloadRequest(candidate: .candidate(foreign), force: true))
        #expect(saved.location != first.location)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
    }

    @Test(arguments: [UInt64(134217727), 134217728, 134217729])
    func sizeLimitIsCheckedBeforeAnyFileAllocation(size: UInt64) throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        if size <= 134217728 {
            _ = try DownloadReception(request: downloadRequest(size: size), directory: DownloadDirectory(root: root))
        } else {
            #expect(throws: DownloadIssue.invalidSize) { try DownloadReception(request: downloadRequest(size: size), directory: DownloadDirectory(root: root)) }
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

@Suite struct DownloadStoragePreservationTests {
    @Test func failureAfterAPartialWriteCleansOnlyItsOwnTemporary() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root, fault: .writeAfter(1)))
        let raw = try SyntheticHex.decode(downloadContract().expected_hex)
        try receiver.feed(downloadSizeFrame() + downloadDataFrame(Data([raw[0]]), end: 1), at: .zero)
        #expect(receiver.received == 1)
        #expect(throws: DownloadIssue.storageFailure) { try receiver.feed(downloadDataFrame(Data(raw.dropFirst()), end: 73), at: .zero) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func differentContentKeepsBothAndSameContentKeepsEditsWithoutOverwriting() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try downloadSave(root)
        let title = root.appendingPathComponent("title.txt"), transcript = root.appendingPathComponent("transcript.txt")
        try Data("synthetic-edited-title".utf8).write(to: title)
        try Data("synthetic-transcript".utf8).write(to: transcript)
        let request = downloadRequest(candidate: .candidate(downloadCandidate(original)), force: true)
        #expect(try downloadSave(root, request: request).location == original.location)
        var altered = try SyntheticHex.decode(downloadContract().expected_hex)
        altered[28] ^= 1
        var page = Array(altered[0..<42]); page.replaceSubrange(22..<26, with: [0,0,0,0])
        let crc = DownloadOgg.pageChecksum(page)
        altered.replaceSubrange(22..<26, with: (0..<4).map { UInt8(truncatingIfNeeded: crc >> ($0 * 8)) })
        let new = try downloadSave(root, request: request, bytes: altered)
        #expect(new.location != original.location && new.contentDigest != original.contentDigest)
        #expect(try Data(contentsOf: original.location) == SyntheticHex.decode(downloadContract().expected_hex))
        #expect(try Data(contentsOf: new.location) == altered)
        #expect(try Data(contentsOf: title) == Data("synthetic-edited-title".utf8))
        #expect(try Data(contentsOf: transcript) == Data("synthetic-transcript".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 4)
    }

    @Test func symlinkCandidateIsNeverFollowedOrRemoved() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try downloadSave(root)
        let link = root.appendingPathComponent("candidate-link.ogg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original.location)
        let copy = LocalCopy(location: link, byteCount: 73, contentDigest: original.contentDigest)
        let saved = try downloadSave(root, request: downloadRequest(candidate: .candidate(downloadCandidate(copy)), force: true))
        #expect(saved.location != link)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == original.location.path)
        #expect(try Data(contentsOf: original.location) == SyntheticHex.decode(downloadContract().expected_hex))
    }
}
