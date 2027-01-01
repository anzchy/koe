import Testing
@testable import KoeAppCore

@MainActor @Suite(.timeLimit(.minutes(1))) struct NetworkDemoTests {
    /// Plays one demo without real waiting and returns it once `isShown`.
    private func play(_ name: String, until isShown: (SwitchPhase) -> Bool) async -> NetworkSwitchModel? {
        guard let demo = DemoSwitches.steps[name] ?? DemoSwitches.results[name] else { return nil }
        let run = demo.run { _ in await Task.yield() }
        await run.begin()
        for _ in 0..<100_000 where !isShown(run.model.phase) { await Task.yield() }
        return run.model
    }

    /// Ends what the demo keeps running.
    private func stop(_ model: NetworkSwitchModel?) { model?.cancel() }

    private let loginSteps = ["import", "unreadable", "login-again", "login-kept", "login-replaced", "login-not-replaced"]

    @Test func everyStepCanBeLookedAt() async {
        let expected: [String: SwitchPhase] = [
            "login": .enteringLogin, "looking": .looking, "confirm": .confirming([]), "notes": .confirming([.wifiOff, .otherNetwork, .vpn]),
            "similar-confirm": .confirming([.similarRange]),
            "no-adapter": .refused(.noAdapter), "several": .refused(.severalAdapters), "unsettled": .refused(.unsettled),
            "not-recorded": .refused(.notRecorded), "preparing": .preparing,
            "joining": .joining(.waiting), "wifi-off": .joining(.wifiOff), "no-address": .joining(.noAddress),
            "similar": .joining(.similarRange), "cannot-tell": .joining(.cannotTell), "checking": .joining(.checking),
            "refused": .joining(.refused), "timed-out": .joining(.timedOut), "no-wifi-route": .joining(.notOverWiFi),
            "denied": .joining(.localNetworkDenied), "unreachable": .joining(.unreachable),
            "connected": .connected, "card-confirmed": .confirmed, "closing": .closing, "restoring": .restoring
        ]
        for (name, phase) in expected {
            let model = await play(name) { $0 == phase }
            #expect(model?.phase == phase, "\(name)")
            #expect(model?.isDemo == true && model?.isPresented == true)
            stop(model)
        }
        #expect(Set(DemoSwitches.steps.keys) == Set(expected.keys).union(loginSteps)) // those are below
        let joining = expected.values.compactMap { phase -> JoinStatus? in
            if case .joining(let status) = phase { status } else { nil }
        }
        let refused = expected.values.compactMap { phase -> SwitchRefusal? in
            if case .refused(let refusal) = phase { refusal } else { nil }
        }
        #expect(Set(joining) == Set(JoinStatus.allCases) && Set(refused) == Set(SwitchRefusal.allCases))
    }

    @Test func everyResultCanBeLookedAt() async {
        var originals: Set<OriginalNetwork> = [], endings: Set<SwitchEnding> = [], internet: Set<InternetAnswer> = []
        var hotspots: Set<HotspotEnd> = []
        for name in DemoSwitches.results.keys {
            let model = await play(name) { if case .finished = $0 { true } else { false } }
            if case .finished(let report) = model?.phase {
                originals.insert(report.original)
                endings.insert(report.ending)
                internet.insert(report.internet)
                if let hotspot = report.hotspot { hotspots.insert(hotspot) }
            } else {
                Issue.record("\(name) has no result")
            }
            stop(model)
        }
        #expect(originals == Set(OriginalNetwork.allCases))
        #expect(endings == Set(SwitchEnding.allCases))
        #expect(internet == Set(InternetAnswer.allCases))
        #expect(hotspots == Set(HotspotEnd.allCases))
    }

    @Test func loginStatesCanBeLookedAt() async {
        let missing = await play("import") { $0 == .confirming([]) }
        #expect(missing?.login.state == .missing)
        let asked = await play("login") { $0 == .enteringLogin }
        #expect(asked?.login.state == .missing)
        let unreadable = await play("unreadable") { $0 == .confirming([]) }
        #expect(unreadable?.login.state == .unreadable)
        for (name, notice) in [("login-again", nil), ("login-kept", .kept), ("login-replaced", .replaced),
                               ("login-not-replaced", .notReplaced)] as [(String, HotspotLoginNotice?)] {
            let shown = await play(name) { $0 == .confirming([]) }
            await shown?.login.settle()
            #expect(shown?.login.notice == notice, "\(name)")
            #expect(shown?.login.isEditing == (notice == nil || notice == .notReplaced), "\(name)")
        }
        let failed = await play("not-joined") { if case .finished = $0 { true } else { false } }
        #expect(failed?.mayLoginBeWrong == true)
    }

    @Test func loginCanBeLookedAtInTheSettings() async {
        for (name, state) in [("", HotspotLoginState.ready), (DemoSwitches.withoutLogin, .missing)] {
            let arguments = ["koe", "--demo=connect", "--card=connected", "--network=" + name]
            let network = NetworkSwitchModel.from(arguments: arguments), card = CardModel.from(arguments: arguments)
            network.loadLogin(of: card)
            await network.settle()
            #expect(network.hasLogin(of: card) && network.login.state == state && network.phase == .idle)
        }
    }

    // Any demo argument, also a mistyped one, must keep away from the real network.
    @Test(arguments: ["--demo", "--demo=library", "--demo=typo"])
    func demoNeverUsesTheRealNetwork(argument: String) async {
        for extra in [[], ["--network=typo"]] {
            let model = NetworkSwitchModel.from(arguments: ["koe", argument] + extra)
            #expect(model.isDemo)
            model.load()
            await model.settle()
            #expect(model.phase == .idle)
        }
    }

    @Test func normalStartIsNotADemo() {
        #expect(!NetworkSwitchModel.from(arguments: ["koe", "--network=joining"]).isDemo)
    }
}
