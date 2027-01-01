import Foundation

@_spi(CardAccess) public enum CardAccessStage: Sendable { case authorizationWait, discovery, connection, authentication }

/// Optional measurement of one caller operation. It cannot change the operation:
/// access behaves the same without an observer. Implementations choose the clock.
@_spi(CardAccess) public protocol CardAccessObserver: Sendable {
    /// Discovery or connection passed its busy checks and is about to use the radio.
    func accepted() async
    func now() async -> Duration
    /// `attempt` is set for a download. `occurred` is false for a stage that was not needed.
    func record(_ stage: CardAccessStage, attempt: UUID?, began: Duration, ended: Duration,
                succeeded: Bool?, occurred: Bool) async throws
    /// The transport confirmed that it submitted the download command.
    func submitted(attempt: UUID, at moment: ContinuousClock.Instant) async
}

extension CardAccessObserver {
    func finished(_ stage: CardAccessStage, since began: Duration, succeeded: Bool?) async {
        try? await record(stage, attempt: nil, began: began, ended: await now(), succeeded: succeeded, occurred: true)
    }
}
