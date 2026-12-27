#if os(macOS)
import Foundation
import CryptoKit
import KoeStore
import KoeDownload

// Explicit roots only; this command never discovers a user's default library.
enum StoreCommands {
    static func run(_ args: [String]) async -> Int32? {
        if args.first == "--store-test-v1" { return await fixture(args) }
        guard args.first == "library" else { return nil }
        var phase = StorePhase.open
        do {
            guard args.count >= 4, let uuid = UUID(uuidString: args[3]) else { throw StoreIssue.invalidRequest }
            let root = try ManagedLibraryRoot(location: URL(fileURLWithPath: args[2]), libraryID: LibraryID(uuid))
            let command = args[1]
            guard ["create", "inspect", "register", "lookup"].contains(command),
                  args.count == ((command == "register" || command == "lookup") ? 5 : 4) else { throw StoreIssue.invalidRequest }
            let library = try await KoeLibrary.open(command == "create" ? .createNew(root) : .openExisting(root))
            do {
                switch command {
                case "register":
                    phase = .registration
                    let request = try JSONDecoder().decode(CompleteCopyRegistration.self, from: Data(contentsOf: URL(fileURLWithPath: args[4])))
                    _ = try await library.registerCompleteCopy(request)
                    print("LIBRARY registration=confirmed")
                case "lookup":
                    phase = .query
                    guard let id = UUID(uuidString: args[4]) else { throw StoreIssue.invalidRequest }
                    guard try await library.recording(RecordingID(id)) != nil else { throw StoreIssue.notFound }
                    print("LIBRARY record=found")
                default: print("LIBRARY open=confirmed")
                }
                await library.close(); return 0
            } catch { await library.close(); throw error }
        } catch {
            diagnostic(phase: phase, issue: error as? StoreIssue ?? .storageUnavailable)
            return 1
        }
    }
    private static func diagnostic(phase: StorePhase, issue: StoreIssue) {
        let value = StoreDiagnostic(phase: phase, issue: issue)
        let bytes = (try? JSONEncoder().encode(value)) ?? Data("{\"issue\":\"storageUnavailable\"}".utf8)
        FileHandle.standardError.write(bytes + Data([10]))
    }

    private enum Action: String, Codable, Sendable { case create, registerNew, registerExisting, query, openExisting, hold, validatePath }
    private struct Request: Codable, Sendable {
        let action: Action
        let root: ManagedLibraryRoot
        let registration: CompleteCopyRegistration?
        let completeInput: URL?
        let recordingID: RecordingID?
        let operationID: OperationID?
        let rawRelativePath: String?
    }
    private struct Reply: Codable, Sendable {
        let status: String
        let issue: StoreIssue?
        let record: RegisteredRecording?
        let candidateCount: Int?
        init(_ status: String, issue: StoreIssue? = nil, record: RegisteredRecording? = nil, candidateCount: Int? = nil) {
            self.status = status; self.issue = issue; self.record = record; self.candidateCount = candidateCount
        }
    }
    private static func isRegular(_ path: URL) -> Bool {
        guard let values = try? path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
    private static func fixture(_ args: [String]) async -> Int32 {
        var response: URL?
        var phase = StorePhase.open
        do {
            guard args.count == 4 else { throw StoreIssue.invalidRequest }
            let sandbox = URL(fileURLWithPath: args[1]).standardizedFileURL
            let temporaryPath = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
            let temporary = temporaryPath.hasSuffix("/") ? temporaryPath : temporaryPath + "/"
            guard sandbox.lastPathComponent.hasPrefix("koe-c1-"),
                  sandbox.resolvingSymlinksInPath().path.hasPrefix(temporary),
                  isRegular(sandbox.appendingPathComponent(".koe-store-c1-fixture-v1")) else { throw StoreIssue.invalidRequest }
            let requestURL = URL(fileURLWithPath: args[2]).standardizedFileURL
            let responseURL = URL(fileURLWithPath: args[3]).standardizedFileURL
            guard requestURL.deletingLastPathComponent().path == sandbox.path, responseURL.deletingLastPathComponent().path == sandbox.path,
                  requestURL.path != responseURL.path, isRegular(requestURL),
                  !FileManager.default.fileExists(atPath: responseURL.path) else { throw StoreIssue.invalidRequest }
            response = responseURL
            let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: requestURL))
            guard request.root.location.standardizedFileURL.path.hasPrefix(sandbox.path + "/"),
                  request.registration.map({ $0.source.verifiedSerial.hasPrefix("SYNTHETIC-C1-") }) ?? true else { throw StoreIssue.invalidRequest }
            let reply: Reply
            if request.action == .validatePath {
                guard let path = request.rawRelativePath else { throw StoreIssue.invalidRequest }
                _ = try ManagedRelativePath(path); reply = Reply("validPath")
            } else {
                let create = request.action == .create || request.action == .registerNew
                // Verify the independent complete synthetic input before open.
                var bytes: Data?
                if request.action == .registerNew || request.action == .registerExisting {
                    guard let input = request.completeInput, input.deletingLastPathComponent().standardizedFileURL.path == sandbox.path,
                          isRegular(input), let registration = request.registration else { throw StoreIssue.invalidRequest }
                    let data = try Data(contentsOf: input)
                    do { try DownloadOgg.validate(data) } catch { throw StoreIssue.invalidCompleteFile }
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard UInt64(data.count) == registration.copy.byteCount, digest == registration.copy.sha256 else { throw StoreIssue.invalidCompleteFile }
                    bytes = data
                }
                let library = try await KoeLibrary.open(create ? .createNew(request.root) : .openExisting(request.root))
                do {
                    switch request.action {
                    case .registerNew, .registerExisting:
                        phase = .registration
                        guard let registration = request.registration else { throw StoreIssue.invalidRequest }
                        if let bytes {
                            let expectedPath = "audio/" + registration.copy.id.rawValue.uuidString.lowercased() + ".ogg"
                            guard registration.copy.relativePath.value == expectedPath else { throw StoreIssue.unsafeRelativePath }
                            let destination = request.root.location.appendingPathComponent(expectedPath)
                            if request.action == .registerNew || !FileManager.default.fileExists(atPath: destination.path) {
                                try bytes.write(to: destination, options: .withoutOverwriting)
                            }
                        }
                        let first = try await library.registerCompleteCopy(registration)
                        let second = try await library.registerCompleteCopy(registration)
                        guard first == second else { throw StoreIssue.operationConflict }
                        let candidates = try await library.candidates(matching: registration.source)
                        reply = Reply("registered", record: second, candidateCount: candidates.count)
                    case .query:
                        phase = .query
                        guard let recording = request.recordingID, let operation = request.operationID,
                              let record = try await library.recording(recording),
                              let byOperation = try await library.registration(for: operation), record == byOperation else { throw StoreIssue.notFound }
                        reply = Reply("found", record: record)
                    case .hold:
                        // Sole host-only rendezvous. No sleeps or PID-as-lock.
                        FileHandle.standardOutput.write(Data("C1_HELPER_READY\n".utf8))
                        _ = try FileHandle.standardInput.read(upToCount: 1)
                        reply = Reply("closed")
                    default: reply = Reply("opened")
                    }
                    await library.close()
                } catch { await library.close(); throw error }
            }
            try JSONEncoder().encode(reply).write(to: responseURL, options: .withoutOverwriting)
            return 0
        } catch {
            let issue = error as? StoreIssue ?? .storageUnavailable
            if let response { try? JSONEncoder().encode(Reply("rejected", issue: issue)).write(to: response, options: .withoutOverwriting) }
            diagnostic(phase: phase, issue: issue)
            return 1
        }
    }
}
#endif
