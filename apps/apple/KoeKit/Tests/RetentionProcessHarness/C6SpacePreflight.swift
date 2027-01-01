#if os(macOS)
import Foundation
import Darwin

enum C6Refusal: String, Error, Encodable {
    case arguments, notDirectory, notMountPoint, wrongSource, systemVolume, systemDisk, wrongFileSystem, readOnly
    case tooLarge, outputOnVolume, marker, notEmpty, outputPath, outputParent, outputExists, sandbox
}
struct C6VolumeFacts: Sendable {
    var path: String, mountedOn: String, source: String, kind: String
    var rootFileSystem: Bool, readOnly: Bool
    var bytes: UInt64 // UInt64.max when the product overflows
    var device: dev_t, outputDevice: dev_t
    var systemDevices: [dev_t], systemSources: [String]
}
enum C6VolumeRules {
    static let largestVolume: UInt64 = 64 * 1_048_576
    // Pure decision over already collected facts.
    static func refusal(_ facts: C6VolumeFacts, expectedSource: String) -> C6Refusal? {
        if facts.rootFileSystem || facts.systemDevices.contains(facts.device) { return .systemVolume }
        if facts.mountedOn != facts.path { return .notMountPoint }
        guard facts.source == expectedSource, let disk = wholeDisk(facts.source) else { return .wrongSource }
        if facts.systemSources.contains(where: { wholeDisk($0) == disk }) { return .systemDisk }
        if !["apfs", "hfs"].contains(facts.kind) { return .wrongFileSystem }
        if facts.readOnly { return .readOnly }
        if facts.bytes == 0 || facts.bytes > largestVolume { return .tooLarge }
        return facts.outputDevice == facts.device ? .outputOnVolume : nil
    }
    // "/dev/disk9s1" -> "disk9". APFS volumes share the number of their container.
    static func wholeDisk(_ source: String) -> String? {
        guard source.hasPrefix("/dev/disk") else { return nil }
        let rest = source.dropFirst(9), digits = rest.prefix { $0.isASCII && $0.isNumber }, tail = rest.dropFirst(digits.count)
        return digits.isEmpty || !(tail.isEmpty || tail.first == "s") ? nil : "disk" + digits
    }
}
func c6Text<Value>(_ value: Value) -> String { withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }

// Ordinary, single-linked, owned file with exactly these bytes.
func c6MarkerIdentity(_ directory: Int32, _ name: String, _ expected: Data) -> C6Identity? {
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC); guard fd >= 0 else { return nil }
    defer { close(fd) }
    var value = stat(), parent = stat()
    guard fstat(fd, &value) == 0, fstat(directory, &parent) == 0, value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
          value.st_uid == geteuid(), value.st_dev == parent.st_dev, value.st_size == off_t(expected.count) else { return nil }
    var bytes = [UInt8](repeating: 0, count: expected.count + 1)
    return read(fd, &bytes, bytes.count) == expected.count && Data(bytes.prefix(expected.count)) == expected ? C6Identity(value) : nil
}

// The accepted dedicated volume. Only `accept` creates one.
final class C6Volume: C6Anchor {
    static let marker = ".koe-c6-controlled-space-v1", markerBytes = Data("koe-c6-controlled-space-v1\n".utf8)
    let directory: C6Directory, kind: String, source: String, bytes: UInt64
    private let identifier: [Int32], markerIdentity: C6Identity
    var fd: Int32 { directory.fd }
    var device: dev_t { directory.device }
    var url: URL { URL(fileURLWithPath: directory.path, isDirectory: true) }
    private init(directory: C6Directory, facts: C6VolumeFacts, identifier: [Int32], marker: C6Identity) {
        self.directory = directory; kind = facts.kind; source = facts.source; bytes = facts.bytes; self.identifier = identifier; markerIdentity = marker
    }
    private static func identifier(_ info: statfs) -> [Int32] { [info.f_fsid.val.0, info.f_fsid.val.1] }
    static func accept(_ path: String, expectedSource: String, outputDevice: dev_t) throws -> C6Volume {
        guard path.hasPrefix("/"), let directory = C6Directory(path) else { throw C6Refusal.notDirectory }
        var info = statfs(); guard fstatfs(directory.fd, &info) == 0 else { throw C6Refusal.notMountPoint }
        var devices: [dev_t] = [], sources: [String] = []
        for system in ["/", "/System/Volumes/Data", NSHomeDirectory()] {
            var value = stat(), mounted = statfs()
            guard stat(system, &value) == 0, statfs(system, &mounted) == 0 else { throw C6Refusal.systemVolume }
            devices.append(value.st_dev); sources.append(c6Text(mounted.f_mntfromname))
        }
        let (size, overflow) = UInt64(info.f_blocks).multipliedReportingOverflow(by: UInt64(info.f_bsize))
        let facts = C6VolumeFacts(path: path, mountedOn: c6Text(info.f_mntonname), source: c6Text(info.f_mntfromname), kind: c6Text(info.f_fstypename),
            rootFileSystem: info.f_flags & UInt32(MNT_ROOTFS) != 0, readOnly: info.f_flags & UInt32(MNT_RDONLY) != 0,
            bytes: overflow ? .max : size, device: directory.device, outputDevice: outputDevice, systemDevices: devices, systemSources: sources)
        if let refusal = C6VolumeRules.refusal(facts, expectedSource: expectedSource) { throw refusal }
        guard let found = c6MarkerIdentity(directory.fd, marker, markerBytes) else { throw C6Refusal.marker }
        let allowed: Set = [marker, ".Trashes", ".fseventsd", ".Spotlight-V100", ".DS_Store"]
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path), Set(names).isSubset(of: allowed) else { throw C6Refusal.notEmpty }
        let volume = C6Volume(directory: directory, facts: facts, identifier: identifier(info), marker: found)
        guard volume.stillBound() else { throw C6Refusal.notMountPoint }
        return volume
    }
    // Same directory, same mount, same marker object.
    func stillBound() -> Bool {
        var info = statfs(), value = stat()
        return directory.stillBound() && fstatfs(fd, &info) == 0 && Self.identifier(info) == identifier
            && c6Text(info.f_mntonname) == directory.path && c6Text(info.f_mntfromname) == source
            && fstatat(fd, Self.marker, &value, AT_SYMLINK_NOFOLLOW) == 0 && value.st_mode & S_IFMT == S_IFREG
            && value.st_nlink == 1 && value.st_size == off_t(Self.markerBytes.count) && C6Identity(value) == markerIdentity
    }
    // The file system may release removed blocks a little later. Bounded wait.
    func hasFree(_ required: UInt64) async -> Bool {
        for _ in 0..<100 {
            var info = statfs(); guard stillBound(), fstatfs(fd, &info) == 0 else { return false }
            if UInt64(info.f_bavail) * UInt64(info.f_bsize) >= required { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

// `check` has no effect on disk; `create` makes the new file, after acceptance.
final class C6ReportFile {
    let parent: C6Directory, name: String
    private var fd: Int32 = -1
    private init(parent: C6Directory, name: String) { self.parent = parent; self.name = name }
    deinit { if fd >= 0 { close(fd) } }
    static func check(_ path: String) throws -> C6ReportFile {
        guard path.hasPrefix("/"), let slash = path.lastIndex(of: "/") else { throw C6Refusal.outputPath }
        let name = String(path[path.index(after: slash)...]), parent = String(path[..<slash])
        guard !["", ".", ".."].contains(name), !parent.isEmpty else { throw C6Refusal.outputPath }
        var value = stat(), existing = stat()
        guard let directory = C6Directory(parent), fstat(directory.fd, &value) == 0, value.st_mode & 0o022 == 0 else { throw C6Refusal.outputParent }
        guard fstatat(directory.fd, name, &existing, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw C6Refusal.outputExists }
        return .init(parent: directory, name: name)
    }
    func create() throws {
        guard parent.stillBound() else { throw C6Refusal.outputParent }
        fd = openat(parent.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw C6Refusal.outputExists }
    }
    func write(_ data: Data) -> Bool {
        var offset = 0
        for _ in 0..<1_024 where offset < data.count {
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, data.count - offset) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        var held = stat(), named = stat()
        return offset == data.count && fsync(fd) == 0 && fstat(fd, &held) == 0 && parent.stillBound()
            && fstatat(parent.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0 && C6Identity(held) == C6Identity(named)
    }
}
#endif
