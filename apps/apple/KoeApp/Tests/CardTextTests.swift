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
            (.identityChanged, .differentCard), (.invalidReply, .notVerified)
        ]
        for (issue, problem) in expected { #expect(CardProblem(issue) == problem) }
        #expect(CardProblem(CredentialFailure(status: -1)) == .keychainUnreadable)
    }
}
