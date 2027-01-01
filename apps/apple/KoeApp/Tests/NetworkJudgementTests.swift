import Foundation
import Testing
@testable import KoeAppCore

@Suite struct NetworkJudgementTests {
    @Test func placeIsReadFromTheWiFiStateAlone() {
        #expect(WiFiReading.missing.place == .noAdapter)
        #expect(WiFiReading.several.place == .severalAdapters)
        #expect(WiFiReading.off.place == .off)
        #expect(WiFiReading.notJoined.place == .notJoined)
        #expect(WiFiReading.noAddress.place == .noAddress)
        #expect(WiFiReading.joined("169.254.3.4", gateway: nil).place == .noAddress) // assigned by the Mac itself
        #expect(WiFiReading.home.place == .elsewhere)
        #expect(WiFiReading.card.place == .cardLike)
        #expect(WiFiReading.similarHome.place == .cardLike)
        #expect(WiFiReading.joined("192.168.0.20", gateway: "192.168.0.254").place == .elsewhere)
        #expect(WiFiReading.joined("192.168.1.20", gateway: "192.168.1.1").place == .elsewhere)
    }

    // MARK: What macOS reports

    private func reading(_ adapters: [WiFiAdapter?]?, _ addresses: [InterfaceAddress]? = []) -> WiFiReading {
        WiFiReading(adapters: adapters, addresses: addresses) { _ in [] }
    }
    private func address(_ interface: String, _ text: String) throws -> InterfaceAddress {
        InterfaceAddress(interface: interface, address: try #require(IPv4(text)), mask: IPv4("255.255.255.0"))
    }

    @Test func adaptersAreReadAsTheyAre() throws {
        let on = WiFiAdapter(name: "wifi0", isOn: true, isJoined: true), off = WiFiAdapter(name: "wifi1", isOn: false, isJoined: false)
        #expect(reading([]) == .missing)
        #expect(reading([off]) == .off)
        #expect(reading([WiFiAdapter(name: "wifi0", isOn: true, isJoined: false)]) == .notJoined)
        #expect(reading([on, WiFiAdapter(name: "wifi1", isOn: true, isJoined: false)]) == .several)
        #expect(reading([on]) == .noAddress)
        let addresses = try [address("wifi0", "169.254.1.1"), address("wifi0", "10.1.2.3"), address("wired0", "10.5.0.2"), address("utun3", "10.6.0.2")]
        let gateway = try #require(IPv4("10.1.2.1"))
        let joined = WiFiReading(adapters: [on, off], addresses: addresses) { $0 == "wifi0" ? [gateway] : [] }
        #expect(joined == .joined("10.1.2.3", gateway: "10.1.2.1", other: true, vpn: true))
    }

    // macOS has an answer for "nothing there" and another one for "could not find out".
    @Test func failedReadingIsNotAnAbsence() {
        let on = WiFiAdapter(name: "wifi0", isOn: true, isJoined: true)
        #expect(reading(nil) == .unreadable)
        #expect(reading([nil]) == .unreadable)
        #expect(reading([on, nil]) == .unreadable)
        #expect(reading([on], nil) == .unreadable)
    }

    // CoreWLAN also says "off" and "not joined" when it failed. An address contradicts both.
    @Test func answerThatTheAddressContradictsIsNotBelieved() throws {
        let off = WiFiAdapter(name: "wifi0", isOn: false, isJoined: false), unused = WiFiAdapter(name: "wifi0", isOn: true, isJoined: false)
        let own = try address("wifi0", "192.168.0.50")
        #expect(reading([off], [own]) == .unreadable)
        #expect(reading([unused], [own]) == .unreadable)
        #expect(reading([WiFiAdapter(name: "wifi0", isOn: false, isJoined: true)]) == .unreadable)
        // Neither an address of its own nor one of another adapter contradicts them.
        #expect(try reading([off], [address("wifi0", "169.254.1.1")]) == .off)
        #expect(try reading([unused], [address("wired0", "10.5.0.2")]).place == .notJoined)
    }

    @Test func unreadableStateDecidesNothing() {
        #expect(WiFiReading.unreadable.place == .unreadable)
        for before in [OriginalWiFi(.home), OriginalWiFi(.off), OriginalWiFi(.notJoined), OriginalWiFi(kind: .joined), OriginalWiFi(kind: .unclear)] {
            let judgement = SwitchJudgement(before, now: .unreadable)
            #expect(judgement.left == .unknown && judgement.original == .unknown && !judgement.isFinal)
        }
        #expect(OriginalWiFi(.unreadable).kind == .unclear)
    }

    // The gateway can be missing for a moment. That is not another network.
    @Test func missingGatewayIsNotAnotherNetwork() {
        let home = OriginalWiFi(.home), partial = WiFiReading.joined("10.1.2.3", gateway: nil)
        #expect(SwitchJudgement(home, now: partial).original == .unknown)
        #expect(!SwitchJudgement(home, now: partial).isFinal) // it may still come
        #expect(SwitchJudgement(OriginalWiFi(partial), now: .home).original == .unknown)
        #expect(SwitchJudgement(OriginalWiFi(partial), now: partial).original == .likely)
        #expect(SwitchJudgement(home, now: .joined("10.9.9.3", gateway: nil)).original == .different)
        // Without its gateway, this home network looks like the card.
        let similar = OriginalWiFi(.joined("192.168.0.20", gateway: "192.168.0.254"))
        #expect(SwitchJudgement(similar, now: .joined("192.168.0.20", gateway: nil)).left == .unknown)
        #expect(SwitchJudgement(similar, now: .joined("192.168.0.20", gateway: nil)).original == .unknown)
    }

    // MARK: What follows from it

    // The card's address can stay for a while after its hotspot closed.
    @Test func otherGatewayInASimilarRangeIsNotFinal() {
        let before = OriginalWiFi(.joined("192.168.0.20", gateway: "192.168.0.254"))
        #expect(!SwitchJudgement(before, now: .similarHome).isFinal)
        #expect(SwitchJudgement(OriginalWiFi(.similarHome), now: .similarHome).isFinal)
    }

    // macOS cuts the zeros at the end off a mask. The bytes are length, family, port, mask.
    @Test func shortenedMaskIsReadAsItIs() {
        let all: [UInt8] = [255, 255, 255, 255]
        let expected = ["0.0.0.0", "255.0.0.0", "255.255.0.0", "255.255.255.0", "255.255.255.255"]
        for (length, text) in expected.enumerated() {
            let given: [UInt8] = [UInt8(4 + length), 0, 0, 0] + all.prefix(length)
            #expect(SystemNetworkReader.mask(given) == IPv4(text))
        }
        #expect(SystemNetworkReader.mask([]) == IPv4("0.0.0.0"))
        let whole: [UInt8] = [16, 2, 0, 0, 255, 255, 240, 0, 9, 9, 9, 9, 9, 9, 9, 9]
        #expect(SystemNetworkReader.mask(whole) == IPv4("255.255.240.0"))
    }

    @Test func leavingTheCardIsNotGuessed() {
        let home = OriginalWiFi(.home)
        for left in [WiFiReading.home, .office, .off, .notJoined, .missing] {
            #expect(SwitchJudgement(home, now: left).left == .yes)
        }
        #expect(SwitchJudgement(home, now: .card).left == .no)
        #expect(SwitchJudgement(home, now: .noAddress).left == .unknown)
        #expect(SwitchJudgement(home, now: .several).left == .unknown)
        // The same addresses may be the card or the network from before.
        #expect(SwitchJudgement(OriginalWiFi(.similarHome), now: .similarHome).left == .unknown)
        #expect(SwitchJudgement(OriginalWiFi(kind: .joined), now: .card).left == .unknown)
        // Once Wi-Fi was turned on, the system may have gone to a network that koe never saw.
        for before in [OriginalWiFi(.off), OriginalWiFi(.notJoined), OriginalWiFi(kind: .off), OriginalWiFi(kind: .notJoined)] {
            for now in [WiFiReading.card, .similarHome] { #expect(SwitchJudgement(before, now: now).left == .unknown) }
            #expect(SwitchJudgement(before, now: .home).left == .yes)
        }
    }

    @Test func originalNetworkWithoutANameIsAtMostLikely() {
        let home = OriginalWiFi(.home)
        #expect(SwitchJudgement(home, now: .home).original == .likely)
        #expect(SwitchJudgement(home, now: .joined("10.1.2.77", gateway: "10.1.2.1")).original == .likely) // a new lease
        #expect(SwitchJudgement(home, now: .office).original == .different)
        #expect(SwitchJudgement(home, now: .joined("10.1.2.3", gateway: "10.1.2.254")).original == .different)
        #expect(SwitchJudgement(home, now: .card).original == .stillOnCard)
        #expect(SwitchJudgement(home, now: .notJoined).original == .notConnected)
        #expect(SwitchJudgement(home, now: .noAddress).original == .noAddress) // perhaps IPv6 only
        #expect(SwitchJudgement(home, now: .off).original == .wifiOff)
        #expect(SwitchJudgement(OriginalWiFi(.similarHome), now: .similarHome).original == .unknown)
        for now in [WiFiReading.home, .office, .card, .off, .notJoined, .similarHome, .several] {
            #expect(SwitchJudgement(home, now: now).original != .confirmed)
        }
    }

    @Test func wiFiThatWasOffOrUnusedCanBeConfirmed() {
        let off = OriginalWiFi(.off), unused = OriginalWiFi(.notJoined)
        #expect(SwitchJudgement(off, now: .off).original == .confirmed)
        #expect(SwitchJudgement(off, now: .home).original == .wifiStillOn)
        #expect(SwitchJudgement(off, now: .notJoined).original == .wifiStillOn)
        #expect(SwitchJudgement(unused, now: .notJoined).original == .confirmed)
        #expect(SwitchJudgement(unused, now: .home).original == .different)
        for now in [WiFiReading.card, .similarHome] {
            #expect(SwitchJudgement(off, now: now).original == .wifiStillOn)
            #expect(SwitchJudgement(unused, now: now).original == .unknown)
            // The address may be an old one that soon goes.
            #expect(!SwitchJudgement(off, now: now).isFinal && !SwitchJudgement(unused, now: now).isFinal)
        }
        #expect(SwitchJudgement(unused, now: .off).original == .wifiOff)
    }

    // After a restart only the kind is known, never which network it was.
    @Test func withoutTheEarlierReadingTheNetworkIsUnknown() {
        #expect(SwitchJudgement(OriginalWiFi(kind: .joined), now: .home).original == .unknown)
        #expect(SwitchJudgement(OriginalWiFi(kind: .joined), now: .home).left == .yes)
        #expect(SwitchJudgement(OriginalWiFi(kind: .off), now: .off).original == .confirmed)
        #expect(SwitchJudgement(OriginalWiFi(kind: .unclear), now: .off).original == .unknown)
    }

    @Test func readingsNeverPrintAddresses() {
        var dumped = ""
        dump(WiFiReading.home, to: &dumped)
        dump(OriginalWiFi(.home), to: &dumped)
        let text = "\(WiFiReading.home)" + String(reflecting: WiFiReading.home) + "\(OriginalWiFi(.home))" + dumped
        #expect(!text.contains("10.1") && !text.contains("167838211"))
    }

    // Reading names needs the location permission, and the user does the switching.
    @Test func appNeverNamesJoinsOrSwitchesANetwork() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources")
        let paths = try FileManager.default.subpathsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        #expect(paths.contains("KoeAppCore/SystemNetworkReader.swift"))
        let refused = ["ssid", "associate(", "setPower", "disassociate", "scanForNetworks", "CoreLocation", "networksetup", "URLSession"]
        for path in paths {
            let text = try String(contentsOf: sources.appending(path: path), encoding: .utf8)
            for word in refused { #expect(!text.contains(word), "\(path): \(word)") }
        }
    }
}
