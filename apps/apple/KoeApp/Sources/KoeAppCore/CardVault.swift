import Foundation

/// 32 hexadecimal digits: a card key or the transport configuration.
public struct CardSecret: Equatable, Sendable, Concealed {
    static let digits = 32
    let text: String

    /// Spaces and line breaks around a pasted value are ignored.
    public init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count == Self.digits, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        self.text = text
    }
}

/// A card whose key is stored. Nothing here is secret.
public struct SavedCard: Hashable, Identifiable, Sendable {
    /// Verified by the card itself; the long-term identity (ADR 0003).
    let serial: String
    public let name: String
    /// From the broadcast. It only finds the stored key for a nearby card.
    let marker: String
    public var id: String { serial }
}

struct CardRecord: Sendable, Concealed {
    let card: SavedCard
    let key: CardSecret
}

/// Gives the stored values their meaning.
struct CardVault: Sendable {
    let store: any CredentialStore
    static let transportAccount = "default"

    private struct Stored: Codable {
        let serial, name, marker, key: String
    }

    func transport() async throws -> CardSecret? {
        try await store.read(.transport, account: Self.transportAccount).flatMap { CardSecret(String(decoding: $0.data, as: UTF8.self)) }
    }

    func save(transport: CardSecret) async throws {
        try await store.write(Self.value(transport), .transport, account: Self.transportAccount)
    }

    func cards() async throws -> [SavedCard] {
        var cards: [SavedCard] = []
        for account in try await store.accounts(.cardKey) {
            if let record = try await record(account) { cards.append(record.card) }
        }
        return cards.sorted { $0.name < $1.name }
    }

    func key(for card: SavedCard) async throws -> CardSecret? { try await record(card.serial)?.key }

    func save(_ record: CardRecord) async throws {
        try await store.write(try Self.value(record), .cardKey, account: record.card.serial)
    }

    static func value(_ record: CardRecord) throws -> CredentialValue {
        let card = record.card
        return CredentialValue(try JSONEncoder().encode(
            Stored(serial: card.serial, name: card.name, marker: card.marker, key: record.key.text)))
    }

    static func value(_ transport: CardSecret) -> CredentialValue { CredentialValue(Data(transport.text.utf8)) }

    // A damaged record counts as missing: the user enters the key again, and it is
    // replaced once the card has accepted that key.
    private func record(_ account: String) async throws -> CardRecord? {
        guard let value = try await store.read(.cardKey, account: account),
              let stored = try? JSONDecoder().decode(Stored.self, from: value.data),
              stored.serial == account, let key = CardSecret(stored.key) else { return nil }
        return CardRecord(card: SavedCard(serial: stored.serial, name: stored.name, marker: stored.marker), key: key)
    }
}
