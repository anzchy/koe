import Foundation

/// Keeps the Mac from falling asleep by itself while something is downloaded.
@MainActor protocol IdleSleepBlocking {
    func hold()
    func release()
}

/// Only sleep from idling is held off: the display may turn off, and closing the lid or
/// choosing Sleep still works. The download then ends and is shown as interrupted.
@MainActor final class IdleSleepBlocker: IdleSleepBlocking {
    private var activity: (any NSObjectProtocol)?

    func hold() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "Downloading recordings")
    }

    func release() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }
}
