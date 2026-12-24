import Foundation
import Testing
import KoeDownload
import KoeTestSupport

@Suite struct DownloadOggTests {
    @Test func eightIndependentOggVectors() throws {
        let contract = try ReceiveContract.load(from: repositoryContractURL())
        #expect(contract.ogg.count == 8)
        for vector in contract.ogg {
            do {
                try DownloadOgg.validate(SyntheticHex.decode(vector.hex))
                #expect(vector.accept, "unexpected Ogg acceptance: \(vector.id)")
                print("OGG \(vector.id) observed=accept expected=\(vector.accept)")
            } catch DownloadIssue.invalidOgg {
                #expect(!vector.accept, "unexpected Ogg rejection: \(vector.id)")
                print("OGG \(vector.id) observed=reject expected=\(vector.accept)")
            } catch { Issue.record("unexpected Ogg execution failure: \(vector.id)") }
        }
    }
}
