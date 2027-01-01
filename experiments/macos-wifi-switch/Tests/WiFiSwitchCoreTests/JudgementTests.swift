import Testing
@testable import WiFiSwitchCore

// 地址取自文档保留网段；卡网段来自仓库已公开的协议说明。
func ip(_ text: String) -> IPv4 { IPv4(text)! }

func network(_ address: String, gateway: String?, name: String? = nil) -> Snapshot {
    Snapshot(powerOn: true, associated: true, name: name.map(Secret.init),
             address: ip(address), mask: ip("255.255.255.0"), gateways: gateway.map { [ip($0)] } ?? [])
}

let home = network("192.0.2.20", gateway: "192.0.2.1")
let other = network("198.51.100.8", gateway: "198.51.100.1")
let onCard = network("192.168.0.2", gateway: "192.168.0.1")
let wifiOff = Snapshot(powerOn: false, associated: false)
let idle = Snapshot(powerOn: true, associated: false)

@Suite struct AddressTests {
    @Test func rejectsMalformedAddresses() {
        for text in ["", "1.2.3", "1.2.3.4.5", "256.0.0.1", "a.b.c.d", "1..2.3", "+1.2.3.4"] {
            #expect(IPv4(text) == nil)
        }
        #expect(IPv4(bytes: [192, 0, 2, 1]) == IPv4("192.0.2.1"))
        #expect(IPv4(bytes: [1, 2]) == nil)
    }

    @Test func selfAssignedAddressIsNotUsable() {
        #expect(ip("169.254.3.4").isLinkLocal)
        #expect(!ip("192.0.2.1").isLinkLocal)
    }
}

@Suite struct PlaceTests {
    @Test func classifiesWithoutReadingTheName() {
        #expect(wifiOff.place() == .wifiOff)
        #expect(idle.place() == .notAssociated)
        #expect(home.place() == .elsewhere)
        #expect(onCard.place() == .cardLike)
        #expect(network("169.254.3.4", gateway: nil).place() == .noAddress)
    }

    @Test func cardMayOmitItsGatewayButAnotherGatewayExcludesIt() {
        #expect(network("192.168.0.2", gateway: nil).place() == .cardLike)
        #expect(network("192.168.0.2", gateway: "192.168.0.254").place() == .elsewhere)
    }

    @Test func homeUsingTheCardSubnetIsAmbiguous() {
        #expect(cardEvidence(original: home, now: onCard) == .connected)
        #expect(cardEvidence(original: onCard, now: onCard) == .ambiguous)
        #expect(cardEvidence(original: home, now: other) == .absent)
    }

    @Test func leavingIsSeparateFromRestoring() {
        #expect(leftCard(original: home, now: other, target: nil) == .yes)
        #expect(restoreVerdict(original: home, now: other) == .different)
        #expect(leftCard(original: home, now: onCard, target: nil) == .no)
        #expect(leftCard(original: onCard, now: onCard, target: nil) == .unknown)
        #expect(leftCard(original: home, now: network("169.254.3.4", gateway: nil), target: nil) == .unknown)
        let named = network("192.168.0.2", gateway: "192.168.0.1", name: "fake-a")
        #expect(leftCard(original: onCard, now: named, target: Secret("fake-a")) == .no)
        #expect(leftCard(original: onCard, now: named, target: Secret("fake-b")) == .yes)
    }
}

@Suite struct RestoreVerdictTests {
    @Test func sameSubnetWithoutNameIsOnlyLikely() {
        #expect(restoreVerdict(original: home, now: home) == .likely)
    }

    @Test func readableNamesDecide() {
        let a = network("192.0.2.20", gateway: "192.0.2.1", name: "fake-a")
        let b = network("192.0.2.20", gateway: "192.0.2.1", name: "fake-b")
        #expect(restoreVerdict(original: a, now: a) == .confirmed)
        #expect(restoreVerdict(original: a, now: b) == .different)
    }

    @Test func neverInfersSuccessFromWeakEvidence() {
        #expect(restoreVerdict(original: home, now: idle) == .notConnected)
        #expect(restoreVerdict(original: home, now: wifiOff) == .wifiStillOff)
        #expect(restoreVerdict(original: home, now: onCard) == .stillOnCard)
        #expect(restoreVerdict(original: onCard, now: onCard) == .unknown)
        #expect(restoreVerdict(original: network("169.254.3.4", gateway: nil), now: home) == .unknown)
    }

    @Test func originallyOffOrIdle() {
        #expect(restoreVerdict(original: wifiOff, now: wifiOff) == .confirmed)
        #expect(restoreVerdict(original: wifiOff, now: idle) == .different)
        #expect(restoreVerdict(original: idle, now: idle) == .confirmed)
        #expect(restoreVerdict(original: idle, now: onCard) == .stillOnCard)
        #expect(restoreVerdict(original: idle, now: home) == .different)
    }
}

@Suite struct OptionTests {
    @Test func defaultIsReadOnly() throws {
        let options = try Options(arguments: [])
        #expect(!options.performSwitch)
        #expect(options.restore == .wait)
    }

    @Test func parsesExplicitSwitch() throws {
        let options = try Options(arguments: ["--switch", "--restore", "reassociate", "--hold", "120",
                                              "--check-port", "--allow-vpn", "--interface", "en1"])
        #expect(options.performSwitch && options.checkPort && options.allowVPN)
        #expect(options.restore == .reassociate && options.hold == 120 && options.interface == "en1")
    }

    @Test func usageErrorNeverEchoesInput() {
        for arguments in [["fake-private-text"], ["--restore", "fake-private-text"], ["--hold", "fake-private-text"],
                          ["--hold", "0"], ["--hold", "9999"], ["--hold"], ["--interface", "fake private"],
                          ["--hold", "30"]] {
            do {
                _ = try Options(arguments: arguments)
                Issue.record("应当拒绝")
            } catch { #expect(!"\(error)".contains("fake")) }
        }
    }
}

@Suite struct SafetyTests {
    @Test func secretsStayHiddenInEveryDescription() {
        let secret = Secret("fake-private-text")
        var dumped = ""
        dump(network("192.0.2.20", gateway: nil, name: "fake-private-text"), to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), dumped] { #expect(!text.contains("fake-private-text")) }
    }

    @Test func planContainsNoNameOrAddress() {
        let text = planLines(network("192.0.2.20", gateway: "192.0.2.1", name: "fake-private-text"),
                             options: Options()).joined()
        #expect(!text.contains("fake-private-text") && !text.contains("192.0.2"))
    }

    @Test func blocksUnsafeStarts() {
        var vpn = home; vpn.vpnSuspected = true
        var allow = Options(); allow.allowVPN = true
        var named = Options(); named.restore = .reassociate
        #expect(switchBlockers(home, options: Options(), remoteSession: false, interfaceCount: 1).isEmpty)
        #expect(!switchBlockers(vpn, options: Options(), remoteSession: false, interfaceCount: 1).isEmpty)
        #expect(switchBlockers(vpn, options: allow, remoteSession: false, interfaceCount: 1).isEmpty)
        #expect(!switchBlockers(home, options: Options(), remoteSession: true, interfaceCount: 1).isEmpty)
        #expect(!switchBlockers(home, options: Options(), remoteSession: false, interfaceCount: 2).isEmpty)
        #expect(!switchBlockers(home, options: named, remoteSession: false, interfaceCount: 1).isEmpty)
    }

    @Test func tunnelNeedsAnIPv4AddressToCountAsVPN() {
        #expect(isTunnel("utun4") && isTunnel("ppp0") && isTunnel("ipsec0"))
        #expect(!isTunnel("en0") && !isTunnel("bridge0"))
    }
}
