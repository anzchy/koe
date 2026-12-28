#if os(macOS)
import Foundation
import CryptoKit
import Testing
import KoeStore
import KoeDownload

@Suite struct KoeCLIPublicStoreWorkflowTests {
    @Test func explicitPublicCreateRegisterInspectLookupUseRealIndependentProcesses() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("koe-c1-public-cli-\(UUID())")
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = try ManagedLibraryRoot(location: sandbox.appendingPathComponent("library"), libraryID: LibraryID())
        let libraryID = root.libraryID.rawValue.uuidString
        let create = try cliRun(["library", "create", root.location.path, libraryID])
        let created = create.0 == 0 && create.1 == Data("LIBRARY open=confirmed\n".utf8) && create.2.isEmpty
        #expect(created)
        guard created else { return } // real behavior failure, never a fake helper fallback
        let payload = Array("C1_PUBLIC_CLI_SYNTHETIC_CONTAINER".utf8)
        var page = [UInt8](repeating: 0, count: 27)
        page.replaceSubrange(0..<4, with: Array("OggS".utf8)); page[5] = 6; page[26] = 1
        page.replaceSubrange(14..<18, with: [21,42,63,84]); page += [UInt8(payload.count)] + payload
        let checksum = DownloadOgg.pageChecksum(page)
        for i in 0..<4 { page[22+i] = UInt8(truncatingIfNeeded: checksum >> (i*8)) }
        let bytes = Data(page); try DownloadOgg.validate(bytes)
        let canary = "SYNTHETIC-C1-PUBLIC-" + UUID().uuidString, copyID = CopyID()
        let copy = LibraryCopy(id: copyID, relativePath: try ManagedRelativePath("audio/" + copyID.rawValue.uuidString.lowercased() + ".ogg"),
            byteCount: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), evidence: .p1StrictOgg)
        try bytes.write(to: root.location.appendingPathComponent(copy.relativePath.value), options: .withoutOverwriting)
        let registration = CompleteCopyRegistration(operationID: OperationID(), attemptID: AttemptID(), recordingID: RecordingID(),
            source: RecordingSource(id: SourceID(), verifiedSerial: canary + "-SOURCE", originalName: canary + "-NAME",
                recordedTime: "20260101000000", byteCount: UInt64(bytes.count)), copy: copy, title: canary + "-TITLE")
        let request = sandbox.appendingPathComponent("public-registration.json")
        try JSONEncoder().encode(registration).write(to: request, options: .withoutOverwriting)
        // These are normal public commands, never --store-test-v1.
        let registered = try cliRun(["library", "register", root.location.path, libraryID, request.path])
        let inspected = try cliRun(["library", "inspect", root.location.path, libraryID])
        let lookedUp = try cliRun(["library", "lookup", root.location.path, libraryID, registration.recordingID.rawValue.uuidString])
        let publicWorkflowPassed = registered.0 == 0 && inspected.0 == 0 && lookedUp.0 == 0
        #expect(publicWorkflowPassed)
        let whitelist = registered.1 == Data("LIBRARY registration=confirmed\n".utf8) && registered.2.isEmpty &&
            inspected.1 == Data("LIBRARY open=confirmed\n".utf8) && inspected.2.isEmpty &&
            lookedUp.1 == Data("LIBRARY record=found\n".utf8) && lookedUp.2.isEmpty
        #expect(whitelist)
        let missing = try cliRun(["library", "lookup", root.location.path, libraryID, UUID().uuidString])
        let diagnostic = try JSONSerialization.jsonObject(with: missing.2) as? [String: Any]
        let rejectedUnknown = missing.0 != 0 && missing.1.isEmpty && diagnostic.map {
            Set($0.keys) == ["version", "phase", "issue"] && $0["phase"] as? String == "query" && $0["issue"] as? String == "notFound"
        } == true
        #expect(rejectedUnknown)
        let output = String(decoding: create.1 + create.2 + registered.1 + registered.2 + inspected.1 + inspected.2 + lookedUp.1 + lookedUp.2 + missing.1 + missing.2, as: UTF8.self)
        let redacted = !output.contains(canary) && !output.contains(root.location.path) && !output.contains(copy.sha256)
        #expect(redacted)
        let reader = try await KoeLibrary.open(.openExisting(root))
        do {
            let durable = try await reader.registration(for: registration.operationID) == RegisteredRecording(libraryID: root.libraryID, registration: registration)
            #expect(durable) // domain values may contain local metadata; not a diagnostic
            await reader.close()
        } catch { await reader.close(); throw error }
        let intact = try Data(contentsOf: root.location.appendingPathComponent(copy.relativePath.value)) == bytes
        #expect(intact) // synthetic container only, no playback/device claim
    }
}
#endif
