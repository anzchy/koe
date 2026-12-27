#if os(macOS)
import Foundation
import C1GRDBProbe

// The executable is a host-only tool. No Process dependency enters the library.
private func child(_ command: String, root: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    process.arguments = [command, "--root", root.path]
    let output = Pipe(); process.standardOutput = output; process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationReason == .exit, process.terminationStatus == 0,
          data.count < 4096, let value = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          value["status"] as? String == "passed", value["stage"] as? String == command else {
        throw CapabilityProbeFailure.unexpectedValue
    }
}
private func execute() throws -> String {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.count == 3, arguments[1] == "--root" else { throw CapabilityProbeFailure.unsafeRoot }
    let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
    switch arguments[0] {
    case "seed": try CapabilityProbe.prepare(root: root); try CapabilityProbe.seed(root: root)
    case "read": try CapabilityProbe.verify(root: root)
    case "backup": try CapabilityProbe.backup(root: root)
    case "read-backup": try CapabilityProbe.verify(root: root, backup: true)
    case "migrate": try CapabilityProbe.migrate(root: root)
    case "roundtrip":
        // seed exits and closes SQLite before a new independent process reads.
        try child("seed", root: root); try child("read", root: root)
        try child("backup", root: root); try child("read-backup", root: root)
        try child("migrate", root: root); try child("read", root: root)
    default: throw CapabilityProbeFailure.unexpectedValue
    }
    return arguments[0]
}
do {
    let stage = try execute()
    print("{\"schema\":1,\"status\":\"passed\",\"stage\":\"\(stage)\"}")
} catch {
    let reason = (error as? CapabilityProbeFailure)?.rawValue ?? "grdbOperationFailed"
    print("{\"schema\":1,\"status\":\"failed\",\"reason\":\"\(reason)\"}")
    exit(1)
}
#endif
