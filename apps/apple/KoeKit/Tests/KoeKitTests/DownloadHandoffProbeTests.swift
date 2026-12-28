import Foundation
import Darwin
import Testing
import KoeDownload
import KoeTestSupport

@Suite struct DownloadHandoffProbeTests {
    @Test func preparingActualStrictMaterialNeitherPublishesNorDiscardsAndUnownedCancellationKeepsP1Policy() throws {
        let root = URL(fileURLWithPath: downloadPrivateRoot().path, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        try receiver.feed(downloadNormalWire(), at: .zero)
        let material = try receiver.prepareWindow(at: .zero)
        #expect(material.partialLocation.deletingLastPathComponent() == root)
        #expect(material.destination.deletingLastPathComponent() == root)
        #expect(try Data(contentsOf: material.partialLocation) == SyntheticHex.decode(downloadContract().expected_hex))
        #expect(!FileManager.default.fileExists(atPath: material.destination.path))
        let same = try receiver.prepareWindow(at: .zero)
        #expect(same.partialLocation == material.partialLocation && same.byteCount == material.byteCount && same.contentDigest == material.contentDigest && same.destination == material.destination && same.inode == material.inode)
        receiver.cancel() // no persistence/receipt owner: unchanged P1 cancellation
        #expect(!FileManager.default.fileExists(atPath: material.partialLocation.path))
    }
    @Test func preparedCapabilityFromAnotherReceiverCannotPublishOrContaminateTheOwner() throws {
        let firstRoot = downloadPrivateRoot(), secondRoot = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: firstRoot); try? FileManager.default.removeItem(at: secondRoot) }
        let first = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: firstRoot))
        let second = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: secondRoot))
        try first.feed(downloadNormalWire(), at: .zero); try second.feed(downloadNormalWire(), at: .zero)
        let owner = try first.prepareWindow(at: .zero), other = try second.prepareWindow(at: .zero)
        #expect(throws: DownloadIssue.staleAttempt) { try second.publishPrepared(owner, at: .zero) }
        #expect(try Data(contentsOf: owner.partialLocation) == SyntheticHex.decode(downloadContract().expected_hex))
        #expect(!FileManager.default.fileExists(atPath: owner.destination.path))
        #expect(!FileManager.default.fileExists(atPath: other.destination.path))
        first.cancel(); second.cancel()
    }
    @Test func actualLinkBeforeUnlinkObserverSeesBothNamesAndThenOnlyPublishedCopy() throws {
        let root = downloadPrivateRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let receiver = try DownloadReception(request: downloadRequest(), directory: DownloadDirectory(root: root))
        try receiver.feed(downloadNormalWire(), at: .zero)
        let prepared = try receiver.prepareWindow(at: .zero)
        var linkObserved = false, cleanupObserved = false
        let copy = try receiver.publishPrepared(prepared, at: .zero) { phase, actual in
            if phase == .linkedBeforeTemporaryUnlink {
                linkObserved = true
                #expect(FileManager.default.fileExists(atPath: actual.partialLocation.path))
                #expect(FileManager.default.fileExists(atPath: actual.destination.path))
                var part = stat(), destination = stat()
                #expect(lstat(actual.partialLocation.path, &part) == 0 && lstat(actual.destination.path, &destination) == 0)
                #expect(part.st_dev == destination.st_dev && part.st_ino == destination.st_ino)
                #expect(part.st_nlink == 2 && destination.st_nlink == 2)
            }
            if phase == .afterTemporaryCleanupAttempt {
                cleanupObserved = true
                #expect(!FileManager.default.fileExists(atPath: actual.partialLocation.path))
                #expect(FileManager.default.fileExists(atPath: actual.destination.path))
            }
        }
        #expect(linkObserved && cleanupObserved)
        #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
        receiver.cancel()
        #expect(try Data(contentsOf: copy.location) == SyntheticHex.decode(downloadContract().expected_hex))
    }
}
