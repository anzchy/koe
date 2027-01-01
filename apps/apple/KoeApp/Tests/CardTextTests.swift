import KoeSession
import Testing
@testable import KoeAppCore

@Suite struct CardTextTests {
    @Test func everyProblemHasItsOwnSentenceAndOneAction() {
        let all = CardProblem.allCases
        #expect(Set(all.map(\.title)).count == all.count)
        #expect(all.allSatisfy { !$0.note.isEmpty && !$0.button.isEmpty })
        #expect(CardProblem.bluetoothOff.action == .openBluetoothSettings)
        #expect(CardProblem.permissionDenied.action == .openPrivacySettings)
        #expect(CardProblem.wrongKey.action == .editKey)
    }

    // Only the card's explicit refusal means a wrong key.
    @Test(arguments: [ConnectionIssue.invalidReply, .staleReply, .authenticationTimeout, .sendUnknown, .interrupted,
                      .connectionFailed, .missingSerial, .cryptoUnavailable, .busy])
    func otherFailuresAreNotCalledAWrongKey(issue: ConnectionIssue) {
        #expect(CardProblem(issue) != .wrongKey)
        #expect(!CardProblem(issue).title.contains("密钥"))
    }

    @Test func issuesMapToTheirProblem() {
        let expected: [(ConnectionIssue, CardProblem)] = [
            (.authenticationRejected, .wrongKey), (.bluetoothOff, .bluetoothOff), (.permissionDenied, .permissionDenied),
            (.noDevice, .notFound), (.scanTimeout, .scanNotStarted), (.connectionTimeout, .timeout),
            (.authenticationTimeout, .timeout), (.interrupted, .interrupted), (.connectionFailed, .notConnected),
            (.unverifiedFirmware, .unverifiedFirmware), (.firmwareConflict, .unverifiedFirmware),
            (.identityChanged, .differentCard), (.identityConflict, .unknown), (.invalidReply, .notVerified)
        ]
        for (issue, problem) in expected { #expect(CardProblem(issue) == problem) }
        #expect(CardProblem(CredentialFailure(status: -1)) == .keychainUnreadable)
    }

    @Test func failedReadNamesWhatWentWrong() {
        func problem(_ code: CardReadFailure.Code) -> CardProblem {
            CardProblem(lost: .interrupted, reading: CardReadFailure(phase: .readListWindow, errorCode: code, elapsedMilliseconds: 1))
        }
        #expect(problem(.timeout) == .listTimeout && problem(.poweredOff) == .bluetoothOff && problem(.denied) == .permissionDenied)
        #expect(problem(.identityChanged) == .differentCard)
        for code in [CardReadFailure.Code.malformedFrame, .badCRC, .truncated, .invalidList, .unexpectedResponse, .incompleteWindow] {
            #expect(problem(code) == .listUnreadable)
        }
        #expect(problem(.disconnected) == .interrupted && CardProblem(lost: .interrupted, reading: nil) == .interrupted)
    }

    // Nothing was connected yet, so nothing can have been disconnected.
    @Test func interruptedScanIsNotCalledALostConnection() {
        #expect(CardProblem(ConnectionIssue.interrupted, whileScanning: true) == .scanNotStarted)
        #expect(CardProblem(ConnectionIssue.bluetoothOff, whileScanning: true) == .bluetoothOff)
        #expect(CardProblem.scanNotStarted.action == .scanAgain)
    }

    // Without a chosen card, "connect again" and the like would do nothing.
    @Test(arguments: [ConnectionIssue.bluetoothOff, .permissionDenied, .noDevice, .scanTimeout, .interrupted,
                      .identityConflict, .invalidReply, .staleReply, .busy])
    func everyScanProblemLeadsToAnotherScan(issue: ConnectionIssue) {
        let action = CardProblem(issue, whileScanning: true).action
        let working: [CardAction] = [.scanAgain, .openBluetoothSettings, .openPrivacySettings]
        #expect(working.contains(action))
    }

    @Test func onlyAComparedSerialIsCalledDifferentFromTheSavedOne() {
        for problem in CardProblem.allCases where problem != .differentCard {
            #expect(!problem.note.contains("与保存的不一致"))
        }
        #expect(CardProblem(ConnectionIssue.identityConflict, whileScanning: true) == .unknown)
    }
}
