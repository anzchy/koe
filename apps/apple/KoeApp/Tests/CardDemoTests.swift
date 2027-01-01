import Testing
@testable import KoeAppCore

@MainActor @Suite struct CardDemoTests {
    // Any demo argument, also a mistyped one, must keep away from Bluetooth and the keychain.
    @Test(arguments: ["--demo", "--demo=", "--demo=library", "--demo=connect", "--demo=typo"])
    func demoNeverUsesTheRealCard(argument: String) {
        #expect(CardModel.from(arguments: ["koe", argument]).isDemo)
        #expect(CardModel.from(arguments: ["koe", argument, "--card=typo"]).isDemo)
    }

    @Test func normalStartIsNotADemo() {
        #expect(!CardModel.from(arguments: ["koe", "--card=found"]).isDemo)
    }

    @Test func everyProblemCanBeLookedAt() async {
        for problem in CardProblem.allCases {
            let model = CardModel.from(arguments: ["koe", "--demo=connect", "--card=" + problem.rawValue])
            model.load()
            await model.settle()
            #expect(model.phase == .problem(problem))
        }
    }

    @Test func otherStatesCanBeLookedAt() async {
        func phase(_ name: String) async -> CardPhase {
            let model = CardModel.from(arguments: ["koe", "--demo=connect", "--card=" + name])
            model.load()
            await model.settle()
            return model.phase
        }
        #expect(await phase("idle") == .idle)
        #expect(await phase("scanning") == .scanning)
        #expect(await phase("found") == .choosing)
        #expect(await phase("key") == .enteringKey)
        #expect(await phase("connecting") == .connecting)
        #expect(await phase("connected") == .connected(DemoCards.connected))
        let first = CardModel.from(arguments: ["koe", "--demo=connect", "--card=import"])
        first.load()
        await first.settle()
        #expect(first.transport == .missing)
    }

    @Test func runningDownloadLocksWhatIsStored() async {
        func card(_ download: String) async -> CardModel {
            let model = CardModel.from(arguments: ["koe", "--demo=connect", "--card=connected", "--download=" + download])
            model.load()
            await model.settle()
            return model
        }
        for name in ["receiving", "wifi-receiving", "stopping"] {
            let card = await card(name)
            #expect(card.keyLock != nil && card.transportLock != nil && card.connectedCard != nil)
        }
        for name in ["completed", "interrupted", "typo"] { #expect(await !card(name).isDownloading) }
    }

    @Test func theWholeFirstUseCanBeTried() async {
        let model = CardModel.from(arguments: ["koe", "--demo=connect", "--card=import"])
        model.load()
        await model.settle()
        #expect(model.importTransport(DemoCards.sampleSecret))
        await model.settle()
        model.scan()
        await model.settle()
        model.connectSelected()
        await model.settle()
        #expect(model.submitKey(DemoCards.sampleSecret))
        await model.settle()
        #expect(model.connectedCard != nil && model.notice == .keySaved)
    }
}
