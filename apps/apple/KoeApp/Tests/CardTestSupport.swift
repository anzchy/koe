import Foundation
import KoeSession
@testable import KoeAppCore

// Obviously synthetic material. No real Bluetooth or keychain is used by any test.
enum Synthetic {
    static let key = String(repeating: "11", count: 16)
    static let otherKey = String(repeating: "44", count: 16)
    static let transport = String(repeating: "22", count: 16)
    static let otherTransport = String(repeating: "33", count: 16)
    static let card = DemoCard(name: "Get-Synthetic", prefix: 0x11, serial: "SYNTHETIC-01", key: key, transport: transport)
    static let second = DemoCard(name: "Get-Second", prefix: 0x55, serial: "SYNTHETIC-02", key: otherKey, transport: transport)
}

/// A card model with a simulated radio and an in-memory store.
@MainActor struct CardFixture {
    let radio: DemoRadio
    let store: MemoryCredentialStore
    let model: CardModel

    init(cards: [DemoCard] = [Synthetic.card], store: MemoryCredentialStore = MemoryCredentialStore(),
         withTransport: Bool = true, library: (any CardCopySource)? = nil,
         candidates: any CandidateInventory = SuppliedCandidateInventory(), closing: StuckClosing? = nil) async {
        radio = DemoRadio(cards: cards)
        self.store = store
        model = CardModel(radio: closing?.radio(over: radio) ?? radio, store: store, library: library, candidates: candidates)
        model.load()
        await model.settle()
        if withTransport, model.transport == .missing {
            model.importTransport(Synthetic.transport)
            await model.settle()
        }
    }

    func scan() async { model.scan(); await model.settle() }

    func connect() async { model.connectSelected(); await model.settle() }

    func submit(_ text: String) async { model.submitKey(text); await model.settle() }

    /// Scans, chooses the only card and pairs it.
    func pair(key: String = Synthetic.key) async {
        await scan()
        await connect()
        await submit(key)
    }

    func savedKey(_ card: DemoCard = Synthetic.card) async throws -> String? {
        let vault = CardVault(store: store)
        guard let saved = try await vault.cards().first(where: { $0.serial == card.serial }) else { return nil }
        return try await vault.key(for: saved)?.text
    }

    /// The card goes away while the main actor is busy, so the model is told only after
    /// what the test does next.
    func dropLinksBeforeTheModelHearsOfIt() {
        let radio = radio
        Task.detached { await radio.dropLinks() }
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// Waits for something that the model or radio does on its own time.
    func wait(tries: Int = 500, until condition: () async -> Bool) async -> Bool {
        for _ in 0..<tries {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }
}
