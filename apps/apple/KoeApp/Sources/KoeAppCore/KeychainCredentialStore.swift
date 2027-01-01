import Foundation
import Security

/// Keeps secrets in the file-based keychain of this Mac, normally the login keychain.
///
/// No keychain file is named: a new item goes into the user's default keychain, while
/// reading and updating look through the keychain search list. On most Macs both mean
/// the login keychain, but the user can change either.
///
/// The file-based keychain is chosen explicitly. The data protection keychain
/// takes its access group from an entitlement (SecItem.h, kSecAttrAccessGroup), and
/// the locally signed App has no provisioning profile that could grant one. Here the
/// system trusts the App that created the item, recognised by its signature.
///
/// kSecAttrSynchronizable is left out, which SecItem.h defines as "not synchronized".
/// kSecAttrAccessible does not apply to this keychain: an item can be read while the
/// keychain that holds it is unlocked.
final class KeychainCredentialStore: CredentialStore {
    private let prefix: String
    // The system may ask the user something; that must not hold up other tasks.
    private let queue = DispatchQueue(label: "koe.credentials")

    init(prefix: String = "com.anzchy.koe") { self.prefix = prefix }

    func accounts(_ kind: CredentialKind) async throws -> [String] {
        try await run { [self] in
            var query = item(kind)
            query[kSecMatchLimit] = kSecMatchLimitAll
            query[kSecReturnAttributes] = true
            let found = (try copy(query) as? [[String: Any]]) ?? []
            return found.compactMap { $0[kSecAttrAccount as String] as? String }
        }
    }

    func read(_ kind: CredentialKind, account: String) async throws -> CredentialValue? {
        try await run { [self] in try readNow(kind, account: account) }
    }

    func write(_ value: CredentialValue, _ kind: CredentialKind, account: String) async throws {
        try await run { [self] in try writeNow(value, kind, account: account) }
    }

    func readNow(_ kind: CredentialKind, account: String) throws -> CredentialValue? {
        var query = item(kind, account: account)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        guard let found = try copy(query) else { return nil }
        guard let data = found as? Data else { throw CredentialFailure(status: errSecDecode) }
        return CredentialValue(data)
    }

    // Updates in place. Deleting first would lose the old value if adding failed.
    func writeNow(_ value: CredentialValue, _ kind: CredentialKind, account: String) throws {
        let query = item(kind, account: account)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: value.data] as CFDictionary)
        if status == errSecItemNotFound {
            var new = query
            new[kSecValueData] = value.data
            new[kSecAttrLabel] = kind.label
            status = SecItemAdd(new as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw CredentialFailure(status: status) }
    }

    func item(_ kind: CredentialKind, account: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain: false,
            kSecAttrService: prefix + "." + kind.rawValue
        ]
        if let account { query[kSecAttrAccount] = account }
        return query
    }

    private func copy(_ query: [CFString: Any]) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialFailure(status: status) }
        return result
    }

    private func run<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: body)) }
        }
    }
}

private extension CredentialKind {
    /// The name shown by Keychain Access and in a system question.
    var label: String {
        switch self {
        case .cardKey: "koe 录音卡密钥"
        case .transport: "koe 传输层配置"
        case .hotspot: "koe 录音卡热点"
        }
    }
}
