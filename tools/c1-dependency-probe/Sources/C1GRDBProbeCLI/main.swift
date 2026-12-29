#if os(macOS)
import Foundation
import C1GRDBProbe

private func emit(_ fields: [String: Any]) {
    // Fixed keys and controlled values only; no error descriptions or child bytes.
    if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    }
}
// The executable is a host-only tool. No Process dependency enters the library.
private func child(_ stage: ProbeChildStage, root: URL) throws {
    emit(["schema": 1, "status": "childStarted", "stage": stage.rawValue])
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    process.arguments = [stage.rawValue, "--root", root.path]
    // Preserve existing combined output behavior until evidence identifies cause.
    let output = Pipe(); process.standardOutput = output; process.standardError = output
    do { try process.run() }
    catch { throw ProbeChildFailure(stage: stage, issue: .launchFailed) }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try ProbeChildProtocol.validate(stage: stage, exitedNormally: process.terminationReason == .exit,
                                    exitCode: process.terminationStatus, output: data)
    emit(["schema": 1, "status": "childPassed", "stage": stage.rawValue, "childExit": 0])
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
        // Each call creates, waits for, and validates a distinct child process.
        try child(.seed, root: root); try child(.read, root: root)
        try child(.backup, root: root); try child(.readBackup, root: root)
        try child(.migrate, root: root); try child(.read, root: root)
    default: throw CapabilityProbeFailure.unexpectedValue
    }
    return arguments[0]
}
do {
    let stage = try execute()
    emit(["schema": 1, "status": "passed", "stage": stage])
} catch let failure as ProbeChildFailure {
    var fields: [String: Any] = ["schema": 1, "status": "failed", "reason": failure.issue.rawValue,
                                 "stage": failure.stage.rawValue]
    if let code = failure.exitCode { fields["childExit"] = code }
    if let reason = failure.childReason { fields["childReason"] = reason.rawValue }
    emit(fields)
    exit(1)
} catch {
    let reason = (error as? CapabilityProbeFailure)?.rawValue ?? "grdbOperationFailed"
    emit(["schema": 1, "status": "failed", "reason": reason])
    exit(1)
}
#endif
