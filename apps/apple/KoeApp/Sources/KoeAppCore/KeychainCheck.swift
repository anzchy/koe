#if DEBUG
import Foundation
import Security

/// A manual check of the real keychain with synthetic values, in Debug builds only:
/// `koe --keychain-check=write|update|read|delete`. Nothing else starts it. It uses its
/// own service name, so it cannot reach the user's stored values.
public enum KeychainCheck {
    private static let option = "--keychain-check="
    private static let account = "synthetic"
    private static let first = CredentialValue(Data("koe-synthetic-1".utf8))
    private static let second = CredentialValue(Data("koe-synthetic-2".utf8))

    /// The line to print and the exit code, or `nil` if the check was not asked for.
    public static func run(arguments: [String]) -> (line: String, code: Int32)? {
        guard let step = arguments.first(where: { $0.hasPrefix(option) })?.dropFirst(option.count) else { return nil }
        let store = KeychainCredentialStore(prefix: "com.anzchy.koe.keychain-check")
        do {
            switch step {
            case "write": try store.writeNow(first, .cardKey, account: account)
            case "update": try store.writeNow(second, .cardKey, account: account)
            case "read":
                let value = try store.readNow(.cardKey, account: account)
                let found = value == first ? "first" : value == second ? "second" : value == nil ? "missing" : "other"
                return ("KEYCHAIN_CHECK read \(found)", found == "first" || found == "second" ? 0 : 1)
            case "delete":
                let status = SecItemDelete(store.item(.cardKey, account: account) as CFDictionary)
                guard status == errSecSuccess else { throw CredentialFailure(status: status) }
            default: return ("KEYCHAIN_CHECK unknown step", 64)
            }
            return ("KEYCHAIN_CHECK \(step) ok", 0)
        } catch {
            return ("KEYCHAIN_CHECK \(step) failed \((error as? CredentialFailure)?.status ?? 0)", 1)
        }
    }
}
#endif
