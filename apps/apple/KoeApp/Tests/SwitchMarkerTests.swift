import Foundation
import Testing
@testable import KoeAppCore

@Suite struct SwitchMarkerTests {
    private func file(_ folder: TestFolder) -> URL { folder.url.appending(path: "support/network-switch.json") }

    @Test func markerIsKeptUntilItIsCleared() async throws {
        let folder = try TestFolder(), url = file(folder)
        #expect(await SwitchMarkerFile(url: url).read() == nil)
        try await SwitchMarkerFile(url: url).save(.joined)
        #expect(await SwitchMarkerFile(url: url).read() == .joined) // as after a restart
        try await SwitchMarkerFile(url: url).save(.off)
        #expect(await SwitchMarkerFile(url: url).read() == .off)
        try await SwitchMarkerFile(url: url).clear()
        #expect(await SwitchMarkerFile(url: url).read() == nil)
        try await SwitchMarkerFile(url: url).clear() // nothing left to clear is no failure
        #expect(try folder.contents() == ["support"]) // no partial file either
    }

    @Test func markerHoldsNothingButTheState() async throws {
        let folder = try TestFolder(), url = file(folder)
        try await SwitchMarkerFile(url: url).save(.joined)
        let content = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(content?.keys.sorted() == ["version", "wifiBefore"])
        #expect(content?["wifiBefore"] as? String == "joined")
    }

    @Test(arguments: ["", "{", "{}", #"{"version":2,"wifiBefore":"off"}"#, #"{"version":1,"wifiBefore":"other"}"#])
    func damagedMarkerStillMeansUnfinished(text: String) async throws {
        let folder = try TestFolder(), url = file(folder)
        try folder.write(text, to: url)
        #expect(await SwitchMarkerFile(url: url).read() == .unclear)
    }

    // A link to a missing file is something, not nothing.
    @Test func danglingLinkMeansUnfinished() async throws {
        let folder = try TestFolder(), url = file(folder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: folder.url.appending(path: "gone"))
        #expect(await SwitchMarkerFile(url: url).read() == .unclear)
    }

    @Test func unwritableFolderIsReported() async throws {
        let folder = try TestFolder(), url = file(folder)
        try folder.write("a file where the folder should be", to: url.deletingLastPathComponent())
        await #expect(throws: (any Error).self) { try await SwitchMarkerFile(url: url).save(.joined) }
    }
}
