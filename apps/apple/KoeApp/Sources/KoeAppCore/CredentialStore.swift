import Foundation

/// What may be stored. A further kind of entry needs only another case.
public enum CredentialKind: String, Sendable {
    /// One for each card; the account is the verified serial number.
    case cardKey = "card-key"
    /// One for the App.
    case transport
    /// Name and password of the card's hotspot. One for each card, like its key.
    case hotspot = "card-hotspot"
}

/// Holds the App's secrets. Writing replaces the earlier value, and a failed
/// write leaves that value as it was.
public protocol CredentialStore: Sendable {
    func accounts(_ kind: CredentialKind) async throws -> [String]
    /// `nil` only when nothing is stored. An unreadable store throws.
    func read(_ kind: CredentialKind, account: String) async throws -> CredentialValue?
    func write(_ value: CredentialValue, _ kind: CredentialKind, account: String) async throws
}

/// The system's result code. It never carries a stored value.
public struct CredentialFailure: Error, Equatable, Sendable {
    public let status: Int32
}

/// Something that must not show its content when printed, dumped or reflected.
public protocol Concealed: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension Concealed {
    public var description: String { "<已隐藏>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: EmptyCollection<Mirror.Child>()) }
}

public struct CredentialValue: Equatable, Sendable, Concealed {
    let data: Data
    init(_ data: Data) { self.data = data }
}
