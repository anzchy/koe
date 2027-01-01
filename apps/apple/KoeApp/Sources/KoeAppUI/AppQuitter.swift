import AppKit
import KoeAppCore

/// Lets the app finish with its library before it quits.
@MainActor public final class AppQuitter: NSObject, NSApplicationDelegate {
    public var model: AppModel?

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task {
            await model.close()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
