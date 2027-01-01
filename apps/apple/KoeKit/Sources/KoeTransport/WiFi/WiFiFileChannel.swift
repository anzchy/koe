import Foundation
import KoeProtocol

public enum WiFiTransferFailure: Error, Equatable, Sendable {
    case invalidEndpoint, timedOut, disconnected
    case connectionFailed // not connected, and the system gave no usable reason
    case connectionRefused, localNetworkDenied
    case wifiUnavailable // no usable Wi-Fi path, or the connection was not on Wi-Fi
    case unexpectedFrame, sizeMismatch, truncated, trailingData
}

// Where the card's file service can be reached. KoeKit ships no default: the
// caller supplies it after joining the hotspot. Only literal local IPv4 addresses
// are accepted, so a file request can never leave for a public host or a name.
public struct WiFiEndpoint: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    // Fixed by the card's file protocol. The address is not: it comes from the caller.
    private static let cardPort: UInt16 = 8080
    let address: String
    let port: UInt16
    public init(cardAddress: String) throws { try self.init(address: cardAddress, port: Self.cardPort) }
    public init(address: String, port: UInt16) throws {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { part -> UInt8? in
            guard let value = UInt8(part), String(value) == part else { return nil }
            return value
        }
        guard port > 0, parts.count == 4, octets.count == 4 else { throw WiFiTransferFailure.invalidEndpoint }
        switch (octets[0], octets[1]) {
        case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254): break
        default: throw WiFiTransferFailure.invalidEndpoint
        }
        self.address = address; self.port = port
    }
    // Connection values stay out of logs, diagnostics and test output.
    public var description: String { "<redacted Wi-Fi endpoint>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

// One connection serves one file. `receive` returns nil ONLY when the peer ended the
// stream in order. After a cancelled task or a local `close`, reads and writes throw
// CancellationError. `close` returns once the socket is gone.
public protocol WiFiByteStream: Sendable {
    func send(_ bytes: Data) async throws
    func receive(upTo maximum: Int) async throws -> Data?
    func close() async
}
public protocol WiFiByteConnecting: Sendable {
    func connect(to endpoint: WiFiEndpoint, timeout: Duration) async throws -> any WiFiByteStream
}

// The ONLY encoder for the Wi-Fi channel. It takes an already checked selected
// file and always asks for offset 0; no other request type can be expressed.
public enum WiFiFileRequest {
    public static func encoded(_ request: BluetoothDownloadRequest) -> Data {
        let name = Data(request.originalName.utf8)
        var bytes = Data(repeating: 0xfc, count: 4)
        for value in [1, UInt32(name.count), 0] { bytes += word(value) }
        return bytes + name
    }
    fileprivate static func word(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }
}

// Checks the Wi-Fi sequence, then restates it in the download frames KoeDownload
// already consumes, so coverage, size, Ogg, digest and publication rules stay in
// one place. The CRC added here is local framing; it is NOT evidence that the
// bytes survived the radio link.
public struct WiFiDownloadReceiver: Sendable {
    private static let chunk = 4096 // body plus 4-byte offset must fit one frame
    private let target: UInt64
    private var decoder = WiFiFrameDecoder()
    // True after a well-formed first reply with the selected file's exact size.
    public private(set) var declared = false
    private var received: UInt64 = 0
    private var failure: (any Error)?
    public private(set) var completed = false
    public init(request: BluetoothDownloadRequest) { target = request.byteCount }

    public mutating func append(_ bytes: Data) throws -> Data {
        if let failure { throw failure }
        do {
            guard !completed || bytes.isEmpty else { throw WiFiTransferFailure.trailingData }
            var output = Data()
            // Moved out while `self` changes with each frame.
            var decoder = self.decoder
            self.decoder = WiFiFrameDecoder()
            defer { self.decoder = decoder }
            try decoder.append(bytes) { frame in
                guard !completed else { throw WiFiTransferFailure.trailingData }
                switch frame {
                case .size(let size):
                    guard !declared else { throw WiFiTransferFailure.unexpectedFrame }
                    guard UInt64(size) == target else { throw WiFiTransferFailure.sizeMismatch }
                    declared = true
                    output += try Frame(command: 0x0245, body: WiFiFileRequest.word(size)).encoded()
                case .data(let data):
                    guard declared else { throw WiFiTransferFailure.unexpectedFrame }
                    guard UInt64(data.count) <= target - received else { throw WiFiTransferFailure.trailingData }
                    for start in stride(from: 0, to: data.count, by: Self.chunk) {
                        let part = data.dropFirst(start).prefix(Self.chunk)
                        received += UInt64(part.count)
                        output += try Frame(command: 0x0345, body: WiFiFileRequest.word(UInt32(received)) + part).encoded()
                    }
                case .done:
                    guard declared else { throw WiFiTransferFailure.unexpectedFrame }
                    guard received == target else { throw WiFiTransferFailure.truncated }
                    completed = true
                    output += try Frame(command: 0x0445, body: WiFiFileRequest.word(UInt32(target))).encoded()
                }
            }
            // A partial frame after completion is extra data too.
            if completed {
                do { try decoder.finish() } catch { throw WiFiTransferFailure.trailingData }
            }
            return output
        } catch {
            // Whatever follows a complete file is extra data, also if it is not a frame.
            let reason: any Error = completed ? WiFiTransferFailure.trailingData : error
            failure = reason
            throw reason
        }
    }
}
