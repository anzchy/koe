import Foundation
import Darwin

// Scoped internal test injection only; production uses the descriptor API and
// has no mutable global provider, path lookup or transient-volume-ID fallback.
enum LibraryIdentityUpgradeStep: Equatable, Sendable {
    case temporarySynced, beforeReplacement, afterReplacement
}
struct LibraryIdentityTestHooks: Sendable {
    let volumeUUID: (@Sendable (Int32) throws -> String?)?
    let upgrade: (@Sendable (LibraryIdentityUpgradeStep) throws -> Void)?
    let inspection: (@Sendable (_ releaseLockAvailable: Bool) throws -> Void)?
    init(volumeUUID: (@Sendable (Int32) throws -> String?)? = nil,
         upgrade: (@Sendable (LibraryIdentityUpgradeStep) throws -> Void)? = nil,
         inspection: (@Sendable (_ releaseLockAvailable: Bool) throws -> Void)? = nil) {
        self.volumeUUID = volumeUUID; self.upgrade = upgrade; self.inspection = inspection
    }
}

enum LibraryVolumeIdentity {
    static func read(_ fd: Int32, provider: (@Sendable (Int32) throws -> String?)? = nil) throws -> String {
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFDIR else { throw StoreIssue.storageUnavailable }
        let value: String?
        if let provider { value = try provider(fd) }
        else { value = try readDescriptor(fd) }
        guard fstat(fd, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              let value, let uuid = UUID(uuidString: value), uuid != UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)) else {
            throw StoreIssue.storageUnavailable
        }
        return uuid.uuidString.lowercased()
    }
    private static func readDescriptor(_ fd: Int32) throws -> String {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = UInt32(ATTR_VOL_INFO) | UInt32(ATTR_VOL_UUID)
        // ATTR_VOL_INFO has no payload. For this single fixed-size attribute,
        // the kernel returns its 4-byte native length followed by uuid_t[16].
        // Decode bytes explicitly rather than trusting Swift struct padding.
        var bytes = [UInt8](repeating: 0, count: 20)
        let code = bytes.withUnsafeMutableBytes { buffer in
            Darwin.fgetattrlist(fd, &attributes, buffer.baseAddress, buffer.count, 0)
        }
        guard code == 0 else { throw StoreIssue.storageUnavailable }
        return try decodeAttributeBuffer(bytes)
    }
    static func decodeAttributeBuffer(_ bytes: [UInt8]) throws -> String {
        guard bytes.count == 20 else { throw StoreIssue.storageUnavailable }
        var length: UInt32 = 0
        withUnsafeMutableBytes(of: &length) { $0.copyBytes(from: bytes.prefix(4)) }
        guard length == 20, bytes[4..<20].contains(where: { $0 != 0 }) else { throw StoreIssue.storageUnavailable }
        let value = UUID(uuid: (bytes[4],bytes[5],bytes[6],bytes[7],bytes[8],bytes[9],bytes[10],bytes[11],
                                bytes[12],bytes[13],bytes[14],bytes[15],bytes[16],bytes[17],bytes[18],bytes[19]))
        return value.uuidString.lowercased()
    }
}
