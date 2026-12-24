import Foundation
import Testing
import KoeProtocol
import KoeSession
import KoeDownload
import KoeTestSupport

func downloadRequest(size: UInt64 = 73, candidate: CandidateMatch = .none, force: Bool = false, name: String = "synthetic") -> DownloadRequest {
    DownloadRequest(session: SessionContext(generation: UUID(), identity: .verifiedSerial("synthetic-card"),
        firmware: FirmwareEvidence(advertisementVersion: "0.2.5", deviceInformationVersion: "0.2.5")),
        entry: RecordingEntry(index: "1", originalName: name, recordedTime: "20260101000000", byteCount: size), candidate: candidate, forceDownload: force)
}
func downloadPrivateRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("koe-download-\(UUID().uuidString)") }
func downloadContract() throws -> ReceiveContract { try ReceiveContract.load(from: repositoryContractURL()) }

// Derive metadata from a valid declaration when present. Missing/malformed wire
// declarations still exercise the receiver against the independent normal size.
private func downloadVectorSize(_ vector: DownloadVector, fallback: UInt64) throws -> UInt64 {
    var decoder = FrameDecoder()
    for notification in vector.notifications {
        let bytes = try SyntheticHex.decode(notification)
        let frames: [Frame]
        do { frames = try decoder.append(bytes) } catch { return fallback }
        for frame in frames where frame.command == 0x0245 && frame.body.count == 4 {
            return Array(frame.body).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << ($1.offset * 8) }
        }
    }
    return fallback
}

@Suite struct DownloadReceptionTests {
    @Test func all36DownloadVectorsUseIndependentBytesAndDigest() throws {
        let contract = try downloadContract()
        #expect(contract.downloads.count == 36)
        let expected = try SyntheticHex.decode(contract.expected_hex)
        for vector in contract.downloads {
            let root = downloadPrivateRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                let size = try downloadVectorSize(vector, fallback: UInt64(expected.count))
                let receiver = try DownloadReception(request: downloadRequest(size: size), directory: DownloadDirectory(root: root))
                for notification in vector.notifications { try receiver.feed(SyntheticHex.decode(notification), at: .zero) }
                let copy = try receiver.finishWindow(at: .zero)
                #expect(vector.accept, "unexpected download acceptance: \(vector.id)")
                #expect(try Data(contentsOf: copy.location) == expected)
                #expect(copy.contentDigest == contract.expected_sha256)
                print("DOWNLOAD \(vector.id) observed=accept expected=\(vector.accept)")
            } catch let issue as DownloadIssue {
                if [.invalidSize, .invalidTransfer, .invalidOgg, .missingCompletion].contains(issue) {
                    if vector.id.hasPrefix("ogg-") { #expect(issue == .invalidOgg, "Ogg validator must reject: \(vector.id)") }
                    #expect(!vector.accept, "unexpected download rejection: \(vector.id)")
                    print("DOWNLOAD \(vector.id) observed=reject expected=\(vector.accept)")
                } else { Issue.record("execution failure, not a vector rejection: \(vector.id)") }
            } catch { Issue.record("unexpected execution error: \(vector.id)") }
            if !vector.accept, FileManager.default.fileExists(atPath: root.path) {
                #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty, "rejected vector left a file: \(vector.id)")
            }
        }
    }
    @Test func oggNegativesReachContainerValidationAtTheirOwnDeclaredSizes() throws {
        let expected: [String: UInt64] = ["ogg-truncated-header": 20, "ogg-truncated-payload": 72,
            "ogg-trailing-junk": 74, "ogg-missing-end": 42, "ogg-wrong-sequence": 58, "ogg-no-beginning": 29]
        for vector in try downloadContract().downloads {
            if let size = expected[vector.id] { #expect(try downloadVectorSize(vector, fallback: 73) == size) }
        }
    }
    @Test func declaredSizeMustStillMatchIndependentSelectedMetadata() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = try DownloadReception(request: downloadRequest(size: 74), directory: DownloadDirectory(root: root))
        #expect(throws: DownloadIssue.invalidSize) { try receiver.feed(downloadNormalWire(), at: .zero) }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

}
