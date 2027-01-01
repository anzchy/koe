import Foundation
@_spi(CardAccess) import KoeSession

typealias ProbeCredentials = CardCredentials
public typealias ProbeReadFailureDiagnostic = CardReadFailure
public extension CardReadFailure {
    var statusText: String { "read_failure stage=\(phase.rawValue) error=\(errorCode.rawValue) elapsed_ms=\(elapsedMilliseconds)" }
}

// Writes the stages of one KoeKit operation into the probe's recorder. The scope is
// fixed when the operation starts; a download attempt always uses its own scope.
actor ProbeAccessTiming: CardAccessObserver {
    private let recorder: ProbeTimingRecorder
    private let scope: ProbeTimingScope
    private let onAccepted: (@Sendable () async -> Void)?
    private var submissions: [UUID: Duration] = [:]
    init(recorder: ProbeTimingRecorder, scope: ProbeTimingScope, onAccepted: (@Sendable () async -> Void)? = nil) {
        self.recorder = recorder; self.scope = scope; self.onAccepted = onAccepted
    }
    func accepted() async { await onAccepted?() }
    func now() async -> Duration { await recorder.now() }
    func record(_ stage: CardAccessStage, attempt: UUID?, began: Duration, ended: Duration,
                succeeded: Bool?, occurred: Bool) async throws {
        let phase: ProbeTimingPhase
        switch stage {
        case .authorizationWait: phase = .authorizationWait
        case .discovery: phase = .discovery
        case .connection: phase = .connection
        case .authentication: phase = .authentication
        }
        try await recorder.record(ProbeTimingInterval(scope: attempt.map(ProbeTimingScope.attempt) ?? scope, phase: phase, began: began, ended: ended,
                                                      succeeded: succeeded, observation: occurred ? .measured : .notOccurred))
    }
    func submitted(attempt: UUID, at moment: ContinuousClock.Instant) async {
        if let value = await recorder.submissionTime(at: moment) { submissions[attempt] = value }
    }
    func submissionTime(for attempt: UUID) -> Duration? { submissions[attempt] }
}
