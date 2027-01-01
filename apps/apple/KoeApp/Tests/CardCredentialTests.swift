import Foundation
import Testing
@testable import KoeAppCore

@Suite struct CardCredentialTests {
    @Test func onlyThirtyTwoHexadecimalDigitsAreAccepted() {
        #expect(CardSecret(Synthetic.key) != nil)
        #expect(CardSecret("  \(Synthetic.key)\n") != nil) // pasted with a line break
        #expect(CardSecret(String(repeating: "aF", count: 16)) != nil)
        for wrong in ["", "11", String(repeating: "1", count: 31), String(repeating: "1", count: 33),
                      String(repeating: "zz", count: 16), String(repeating: "１", count: 32)] {
            #expect(CardSecret(wrong) == nil)
            #expect(CardText.formatHint(wrong) != nil)
        }
        #expect(CardText.formatHint(Synthetic.key) == nil)
    }

    @Test func secretsNeverPrintThemselves() throws {
        let secret = try #require(CardSecret(Synthetic.key))
        let record = CardRecord(card: SavedCard(serial: "SYNTHETIC-01", name: "Get-Synthetic", marker: "111111111111"), key: secret)
        let value = CredentialValue(Data(Synthetic.key.utf8))
        func printed(_ value: Any) -> String {
            var dumped = ""
            dump(value, to: &dumped)
            return "\(value)" + String(describing: value) + String(reflecting: value) + dumped
        }
        for text in [printed(secret), printed(record), printed(value), printed([secret]), printed(Optional(secret) as Any)] {
            #expect(!text.contains("1111"))
            #expect(!text.contains("49, 49")) // the same digits as bytes
        }
        #expect(Mirror(reflecting: secret).children.isEmpty)
        #expect(Mirror(reflecting: record).children.isEmpty)
        #expect(Mirror(reflecting: value).children.isEmpty)
    }

    @Test func vaultKeepsOneRecordForEachCardAndOneTransport() async throws {
        let store = MemoryCredentialStore(), vault = CardVault(store: store)
        #expect(try await vault.transport() == nil)
        #expect(try await vault.cards().isEmpty)
        let first = SavedCard(serial: "SYNTHETIC-01", name: "Get-Synthetic", marker: "111111111111")
        let second = SavedCard(serial: "SYNTHETIC-02", name: "Get-Second", marker: "555555555555")
        let key = try #require(CardSecret(Synthetic.key)), other = try #require(CardSecret(Synthetic.otherKey))
        try await vault.save(CardRecord(card: first, key: key))
        try await vault.save(CardRecord(card: second, key: other))
        try await vault.save(CardRecord(card: first, key: other))
        try await vault.save(transport: key)
        #expect(Set(try await vault.cards()) == [first, second])
        #expect(try await vault.key(for: first) == other)
        #expect(try await vault.key(for: second) == other)
        #expect(try await vault.transport() == key)
    }

    // An unreadable keychain must not look like "nothing saved".
    @Test func readFailureIsNotAnEmptyVault() async {
        let store = MemoryCredentialStore(), vault = CardVault(store: store)
        await store.set(failsReads: true)
        await #expect(throws: CredentialFailure.self) { _ = try await vault.transport() }
        await #expect(throws: CredentialFailure.self) { _ = try await vault.cards() }
    }
}
