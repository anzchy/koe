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

@Suite struct DownloadReceptionTests {
    @Test func all36DownloadVectorsUseIndependentBytesAndDigest() throws {
        let contract = try downloadContract()
        #expect(contract.downloads.count == 36)
        let expected = try SyntheticHex.decode(contract.expected_hex)
        for vector in contract.downloads {
            let root = downloadPrivateRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            do {
                let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
                for notification in vector.notifications { try receiver.feed(SyntheticHex.decode(notification), at: .zero) }
                let copy = try receiver.finishWindow(at: .zero)
                #expect(vector.accept, "unexpected download acceptance: \(vector.id)")
                #expect(try Data(contentsOf: copy.location) == expected)
                #expect(copy.contentDigest == contract.expected_sha256)
                print("DOWNLOAD \(vector.id) observed=accept expected=\(vector.accept)")
            } catch let issue as DownloadIssue {
                guard [.invalidSize, .invalidTransfer, .invalidOgg, .missingCompletion].contains(issue) else {
                    Issue.record("execution failure, not a vector rejection: \(vector.id)"); continue
                }
                #expect(!vector.accept, "unexpected download rejection: \(vector.id)")
                print("DOWNLOAD \(vector.id) observed=reject expected=\(vector.accept)")
            } catch { Issue.record("unexpected execution error: \(vector.id)") }
        }
    }
}
