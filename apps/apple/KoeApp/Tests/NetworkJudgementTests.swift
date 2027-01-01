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
    }

    @Test func originalNetworkWithoutANameIsAtMostLikely() {
        let home = OriginalWiFi(.home)
        #expect(SwitchJudgement(home, now: .home).original == .likely)
        #expect(SwitchJudgement(home, now: .joined("10.1.2.77", gateway: "10.1.2.1")).original == .likely) // a new lease
        #expect(SwitchJudgement(home, now: .office).original == .different)
        #expect(SwitchJudgement(home, now: .joined("10.1.2.3", gateway: "10.1.2.254")).original == .different)
        #expect(SwitchJudgement(home, now: .card).original == .stillOnCard)
        #expect(SwitchJudgement(home, now: .notJoined).original == .notConnected)
        #expect(SwitchJudgement(home, now: .noAddress).original == .notConnected)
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
        #expect(SwitchJudgement(unused, now: .card).original == .stillOnCard)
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
