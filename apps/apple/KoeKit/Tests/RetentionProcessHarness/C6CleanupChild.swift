#if os(macOS)
import Foundation
import Darwin
import KoeStore

// Runs the real LocalRepair cleanup on one synthetic library and stops exactly at
// the requested boundary until its parent kills it. It holds no cleanup logic.
enum C6CleanupChild {
    static let marker = ".koe-c6-cleanup-v1", markerBytes = Data("koe-c6-cleanup-v1\n".utf8)

    // sandbox, library ID, operation ID, boundary. Exit 4: cleanup ended without
    // reaching the boundary; 3: the parent went away. Both leave no ready line.
    static func run(_ arguments: [String]) async throws -> Int32 {
        let boundaries: [String: LocalRepairBoundary] = ["beforeTemporaryUnlink": .beforeTemporaryUnlink, "afterTemporaryUnlink": .afterTemporaryUnlink]
        guard let library = UUID(uuidString: arguments[1]), let operation = UUID(uuidString: arguments[2]), let boundary = boundaries[arguments[3]]
        else { throw C6Refusal.arguments }
        let url = URL(fileURLWithPath: arguments[0], isDirectory: true), temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        var value = stat()
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().path == temporary.path, url.lastPathComponent.hasPrefix("koe-c6-cleanup-"),
              let sandbox = C6Directory(url.path), fstat(sandbox.fd, &value) == 0, value.st_mode & 0o777 == 0o700,
              c6MarkerIdentity(sandbox.fd, marker, markerBytes) != nil, C6Directory(url.path + "/library") != nil else { throw C6Refusal.sandbox }
        alarm(30) // never outlives a lost parent
        let ready = "C6_CLEANUP_READY " + arguments[3] + "\n"
        let opened = try await KoeLibrary.open(.openExisting(ManagedLibraryRoot(location: url.appendingPathComponent("library"), libraryID: LibraryID(library))))
        let repair = LocalRepair(library: opened, observer: { if $0 == boundary { hold(ready) } })
        let result = try await repair.cleanRedundantTemporary(OperationID(operation))
        await opened.close()
        let outcome: String
        switch result.outcome {
        case .removed: outcome = "removed"
        case .alreadyClean: outcome = "alreadyClean"
        case .retained(let reason): outcome = "retained." + reason.rawValue
        }
        C6ControlledSpaceHarness.say("C6_CLEANUP_NOT_HELD " + outcome, to: .standardOutput); return 4
    }
    // Never returns into the cleanup: only SIGKILL, the alarm or a closed input ends it.
    private static func hold(_ ready: String) -> Never {
        let bytes = Array(ready.utf8)
        guard write(STDOUT_FILENO, bytes, bytes.count) == bytes.count else { _exit(3) }
        var byte: UInt8 = 0
        while true {
            let count = read(STDIN_FILENO, &byte, 1)
            if count == 0 || (count < 0 && errno != EINTR) { _exit(3) }
        }
    }
}
#endif
