import Foundation

// In memory only. Never persisted, logged or included in a diagnostic.
@_spi(CardAccess) public actor CardCredentials {
    private var material: SessionKeyMaterial?
    public init() {}
    public func install(device: String, transport: String) throws {
        func bytes(_ text: String) throws -> Data {
            guard text.utf8.count == 32, text.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { throw ConnectionIssue.invalidCredential }
            var result = Data(); var index = text.startIndex
            for _ in 0..<16 { let end = text.index(index, offsetBy: 2); guard let byte = UInt8(text[index..<end], radix: 16) else { throw ConnectionIssue.invalidCredential }; result.append(byte); index = end }
            return result
        }
        material = nil
        material = try SessionKeyMaterial(device: bytes(device), transport: bytes(transport))
    }
    public func keys() throws -> SessionKeyMaterial { guard let material else { throw ConnectionIssue.missingCredential }; return material }
    public func clear() { material = nil }
}
