import Foundation
import Testing
import KoeProtocol
import KoeTestSupport

func repositoryContractURL() -> URL {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<6 { url.deleteLastPathComponent() }
    return url.appendingPathComponent("contracts/p0/v1/receive.json")
}

@Suite struct ListTests {
    @Test func allNineRepositoryVectorsMatchIndependentExpectations() throws {
        let contract = try ReceiveContract.load(from: repositoryContractURL())
        #expect(contract.lists.count == 9)
        for vector in contract.lists {
            let bytes = try vector.notifications.map(SyntheticHex.decode)
            do {
                let entries = try ListResponse.decode(notifications: bytes, independentCount: vector.count)
                #expect(vector.accept, "unexpected acceptance: \(vector.id)")
                #expect(entries.count == vector.count, "wrong count: \(vector.id)")
                if vector.id == "multiple-responses" {
                    #expect(entries == [
                        RecordingEntry(index: "1", originalName: "test-a", recordedTime: "20260101000000", byteCount: 73),
                        RecordingEntry(index: "2", originalName: "test-b", recordedTime: "20260101000001", byteCount: 74)
                    ])
                }
            } catch {
                #expect(!vector.accept, "unexpected rejection: \(vector.id)")
            }
        }
    }
}

@Suite struct ListValidationTests {
    private func response(_ text: String) throws -> Data {
        try Frame(command: 0x43, body: Data(text.utf8)).encoded()
    }

    @Test func responseNotificationBoundariesDoNotChangeEntries() throws {
        let bytes = try response("1,synthetic,20260101000000,73;") + response("2,other,20260101000001,74;")
        let whole = try ListResponse.decode(notifications: [bytes], independentCount: 2)
        let bytewise = try ListResponse.decode(notifications: bytes.map { Data([$0]) }, independentCount: 2)
        #expect(whole == bytewise)
        #expect(whole.map(\.originalName) == ["synthetic", "other"])
    }

    @Test func bothCalendarFormatsNormalizeWithoutCorrectingIllegalDates() throws {
        for stamp in ["20240229123456", "2024-02-29 12:34:56"] {
            let entries = try ListResponse.decode(notifications: [response("1,synthetic,\(stamp),73;")], independentCount: 1)
            #expect(entries.first?.recordedTime == "20240229123456")
        }
        for stamp in ["20230229123456", "2024-13-01 00:00:00", "20240431000000", "00000101000000", "20240101240000", "20240101006000", "20240101000060", "2024-01-01T00:00:00"] {
            #expect(throws: ProtocolFailure.invalidList) {
                try ListResponse.decode(notifications: [response("1,synthetic,\(stamp),73;")], independentCount: 1)
            }
        }
    }

    @Test func invalidMetadataCannotBeEmptySuccess() throws {
        for text in ["1,../escape,20260101000000,73;", "1,a/b,20260101000000,73;", "1,a,20260101000000,0;",
                     "1,a,20260101000000,134217729;", "1,a,20260101000000,18446744073709551616;",
                     "1,a,20260101000000,73;1,b,20260101000000,73;"] {
            #expect(throws: ProtocolFailure.invalidList) {
                try ListResponse.decode(notifications: [response(text)], independentCount: 2)
            }
        }
        #expect(throws: ProtocolFailure.invalidList) {
            try ListResponse.decode(notifications: [Frame(command: 0x43, body: Data([0xff])).encoded()], independentCount: 0)
        }
        #expect(throws: ProtocolFailure.invalidList) {
            try ListResponse.decode(notifications: [FrameTests.empty, Frame(command: 0x0543).encoded()], independentCount: 0)
        }
    }
}

@Suite struct ListWindowTests {
    @Test func pageCountIsCoverageNotDeviceTotalAndOldAPIStillChecksTotals() throws {
        let frame = try listingFrame(6...8)
        #expect(try ListResponse.decodeWindow(notifications: [frame], range: 6...8).count == 3)
        #expect(throws: ProtocolFailure.incompleteList) { try ListResponse.decode(notifications: [frame], independentCount: 8) }
        // Numeric indices are page-local: names, not index values, distinguish new rows.
        #expect(try ListResponse.decodeWindow(notifications: [listingFrame(1...3)], range: 6...8).count == 3)
    }

    @Test func requestBoundsAndResponseLocalIndicesAreIndependent() throws {
        for range in [0...0, 1...6, 997...1001, 1...Int.max] {
            #expect(throws: ProtocolFailure.invalidList) { try ListResponse.decodeWindow(notifications: [], range: range) }
        }
        for index in ["0", "01", "99999999999999999999999999999999"] {
            let frame = try Frame(command: 0x43, body: Data("\(index),synthetic,20260101000000,73;".utf8)).encoded()
            #expect(try ListResponse.decodeWindow(notifications: [frame], range: 1...1).count == 1)
        }
    }
}

@Suite struct ListR2DuplicateTests {
    @Test func oldRowsAcrossFramesDoNotConsumeNewWindowCapacity() throws {
        let previous = try ListResponse.decodeWindow(notifications: [listingFrame(1...5)], range: 1...5)
        let renumbered = try Frame(command: 0x43, body: Data("77,synthetic-1,2026-01-01 00:00:00,73;".utf8)).encoded()
        let frames = try [listingFrame(1...5), renumbered, listingFrame(6...8)]
        let result = try ListResponse.decodeWindow(notifications: frames, range: 6...8, previous: previous)
        #expect(result.map(\.originalName) == ["synthetic-6","synthetic-7","synthetic-8"])
        let oneOld = try ListResponse.decodeWindow(notifications: [renumbered,listingFrame(6...8)], range: 6...8, previous: previous)
        #expect(oneOld.count == 3)
    }
    @Test func oldRowsCannotFillHoleOrPermitOneExtraNewRecord() throws {
        let previous = try ListResponse.decodeWindow(notifications: [listingFrame(1...5)], range: 1...5)
        #expect(throws: ProtocolFailure.incompleteList) {
            try ListResponse.decodeWindow(notifications: [listingFrame(1...5),listingFrame(6...7)], range: 6...8, previous: previous)
        }
        #expect(throws: ProtocolFailure.invalidList) {
            try ListResponse.decodeWindow(notifications: [listingFrame(1...5),listingFrame(6...9)], range: 6...8, previous: previous)
        }
    }
    @Test func sameFrameSameNameDifferentIndexRejectsButCrossFrameRenumberingDeduplicates() throws {
        for pair in [("1","2"),("1","01")] {
            let text = "\(pair.0),a,20260101000000,73;\(pair.1),a,2026-01-01 00:00:00,73;"
            let frame = try Frame(command: 0x43, body: Data(text.utf8)).encoded()
            #expect(throws: ProtocolFailure.invalidList) { try ListResponse.decode(notifications: [frame], independentCount: 1) }
        }
        let first = try Frame(command: 0x43, body: Data("1,a,20260101000000,73;".utf8)).encoded()
        let second = try Frame(command: 0x43, body: Data("2,a,2026-01-01 00:00:00,73;".utf8)).encoded()
        #expect(try ListResponse.decode(notifications: [first,second], independentCount: 1).count == 1)
        let identical = try Frame(command: 0x43, body: Data("1,a,20260101000000,73;1,a,20260101000000,73;".utf8)).encoded()
        #expect(try ListResponse.decode(notifications: [identical], independentCount: 1).count == 1)
    }
}
