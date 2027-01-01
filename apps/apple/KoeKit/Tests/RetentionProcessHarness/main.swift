#if os(macOS)
import Foundation
import Darwin
import KoeStore

private struct Request: Decodable {
    let action: String
    let root: ManagedLibraryRoot
    let record: RetentionDownloadRecord?
    let observations: [RetentionObservation]
    let attemptID: AttemptID
    let registration: CompleteCopyRegistration?
    let completeInput: URL?
}
private struct Reply: Encodable {
    let status: String
    let issue: StoreIssue?
    let history: RetentionHistory?
}
private enum HarnessFailure: Error { case invalidFixture }

// SwiftPM treats main.swift as the executable entry. Top-level await avoids
// combining an @main attribute with that implicit entry point.
if let code = await C6ControlledSpaceHarness.run(Array(CommandLine.arguments.dropFirst())) { exit(code) }
if let code = await C8SizeLimitHarness.run(Array(CommandLine.arguments.dropFirst())) { exit(code) }
await RetentionProcessHarness.main()

private struct RetentionProcessHarness {
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count == 5, arguments[1] == "--c5-retention-test-v1" else {
            reject(); return
        }
        let sandbox = URL(fileURLWithPath: arguments[2], isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let input = URL(fileURLWithPath: arguments[3]).standardizedFileURL
        let output = URL(fileURLWithPath: arguments[4]).standardizedFileURL
        do {
            guard sandbox.deletingLastPathComponent() == temporary,
                  sandbox.lastPathComponent.hasPrefix("koe-c5-retention-"),
                  input.deletingLastPathComponent().resolvingSymlinksInPath() == sandbox,
                  output.deletingLastPathComponent().resolvingSymlinksInPath() == sandbox,
                  input.resolvingSymlinksInPath() == input,
                  !FileManager.default.fileExists(atPath: output.path) else { throw HarnessFailure.invalidFixture }
            let marker = sandbox.appendingPathComponent(".koe-c5-retention-fixture-v1")
            let attributes = try marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  try Data(contentsOf: marker) == Data("c5-isolated-retention-fixture-v1".utf8) else { throw HarnessFailure.invalidFixture }
            let data = try Data(contentsOf: input)
            guard data.count <= 65_536 else { throw HarnessFailure.invalidFixture }
            let request = try JSONDecoder().decode(Request.self, from: data)
            // Compare the exact same directory URL independent of whether the
            // library existed when Foundation inferred its directory hint.
            guard request.root.location.standardizedFileURL.appendingPathComponent("", isDirectory: true)
                    == sandbox.appendingPathComponent("library", isDirectory: true),
                  request.observations.count <= 16,
                  ["writeNew", "writeExisting", "appendExisting", "queryExisting", "prepareNew"].contains(request.action) else { throw HarnessFailure.invalidFixture }
            if let completeInput = request.completeInput {
                guard completeInput.standardizedFileURL == sandbox.appendingPathComponent("complete-synthetic-input.ogg"),
                      completeInput.resolvingSymlinksInPath() == completeInput.standardizedFileURL else { throw HarnessFailure.invalidFixture }
            }
            let reply = await perform(request)
            try JSONEncoder().encode(reply).write(to: output, options: .withoutOverwriting)
            FileHandle.standardOutput.write(Data("C5_RETENTION_HELPER_COMPLETE\n".utf8))
            exit(reply.issue == nil ? 0 : 2)
        } catch {
            reject()
        }
    }
    private static func reject() {
        // Fixed diagnostic only, never an interpolated path, raw error or request.
        if let data = try? JSONEncoder().encode(StoreDiagnostic(phase: .query, issue: .invalidRequest)) {
            FileHandle.standardError.write(data)
        }
        exit(64)
    }
    private static func perform(_ request: Request) async -> Reply {
        var library: KoeLibrary?
        do {
            let create = request.action == "writeNew" || request.action == "prepareNew"
            let opened = try await KoeLibrary.open(create ? .createNew(request.root) : .openExisting(request.root))
            library = opened
            let store = RetentionObservationStore(library: opened)
            if create { try await store.prepare() }
            if request.action == "prepareNew" {
                await opened.close()
                return Reply(status: "prepared", issue: nil, history: nil)
            }
            if request.action == "writeNew", let registration = request.registration {
                guard let input = request.completeInput else { throw StoreIssue.invalidRequest }
                let layout = try await opened.validateManagedRoot()
                let destination = request.root.location.appendingPathComponent(registration.copy.relativePath.value)
                guard destination.deletingLastPathComponent() == layout.audioDirectory else { throw StoreIssue.unsafeRelativePath }
                try Data(contentsOf: input).write(to: destination, options: .withoutOverwriting)
                _ = try await opened.registerCompleteCopy(registration)
            }
            if request.action == "writeNew" || request.action == "writeExisting" {
                guard let record = request.record else { throw StoreIssue.invalidRequest }
                try await store.recordDownload(record)
            }
            if request.action != "queryExisting" {
                for observation in request.observations {
                    try await store.appendObservation(observation, for: request.attemptID)
                }
            }
            let history = try await store.history(for: request.attemptID)
            await opened.close()
            return Reply(status: history == nil ? "notFound" : "found", issue: nil, history: history)
        } catch {
            await library?.close()
            return Reply(status: "refused", issue: error as? StoreIssue ?? .storageUnavailable, history: nil)
        }
    }
}
#endif
