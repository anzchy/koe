import AppKit
import KoeAppCore
import os

/// Lets the app finish with its downloads and its library before it quits.
@MainActor public final class AppQuitter: NSObject, NSApplicationDelegate {
    public var model: AppModel?

    /// Closing the window quits the app, but not while something is downloaded.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        model?.downloads.isActive != true
    }

    /// A click on the Dock icon brings the closed window back.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { true }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        Task {
            if !(await model.close()) {
                Logger(subsystem: "koe", category: "download").error("A download queue could not be settled before quitting.")
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
