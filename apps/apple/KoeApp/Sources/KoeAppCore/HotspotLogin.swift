import Foundation

public enum HotspotLoginProblem: Error, Equatable, Sendable { case name, phrase }

/// The name and password of a card's hotspot, entered once by the user.
struct HotspotLogin: Equatable, Sendable, Concealed {
    let name: String
    let phrase: String

    private struct Stored: Codable { let name, phrase: String }

    /// Only the line breaks of a pasted value are removed: spaces may belong to it.
    static func make(name: String, phrase: String) -> Result<HotspotLogin, HotspotLoginProblem> {
        let name = name.trimmingCharacters(in: .newlines), phrase = phrase.trimmingCharacters(in: .newlines)
        // The limits of Wi-Fi itself: 32 bytes, and 8 to 63 printable ASCII characters.
        guard (1...32).contains(name.utf8.count) else { return .failure(.name) }
        guard (8...63).contains(phrase.utf8.count), phrase.utf8.allSatisfy({ (32...126).contains($0) }) else { return .failure(.phrase) }
        return .success(HotspotLogin(name: name, phrase: phrase))
    }

    /// A damaged entry counts as missing: the user enters it again.
    static func from(_ value: CredentialValue) -> HotspotLogin? {
        guard let stored = try? JSONDecoder().decode(Stored.self, from: value.data) else { return nil }
        return try? make(name: stored.name, phrase: stored.phrase).get()
    }

    /// Two strings can always be encoded.
    var stored: CredentialValue { CredentialValue((try? JSONEncoder().encode(Stored(name: name, phrase: phrase))) ?? Data()) }
}
