import AppKit
import KoeAppCore
import os

/// Lets the app finish with its downloads and its library before it quits.
@MainActor public final class AppQuitter: NSObject, NSApplicationDelegate {
    public var model: AppModel?
    public var network: NetworkSwitchModel?
    /// Opens the main window, or brings it to the front.
    var opensWindow: (() -> Void)?
    /// Tests answer the question here. Never set by the app.
    var confirmsQuitting: (() -> Bool)?

    /// Closing the window quits the app, but not while something is downloaded and not in
    /// the middle of a switch.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        model?.downloads.isActive != true && network?.canQuit ?? true
    }

    /// A click on the Dock icon brings the closed window back.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { true }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if let network, !network.canQuit, !(confirmsQuitting?() ?? Self.askBeforeQuitting(network.quitNotice)) {
            network.show()
            opensWindow?()
            return .terminateCancel
        }
        Task {
            await network?.endForQuit() // a transfer ends before the library it writes to closes
            if !(await model.close()) {
                Logger(subsystem: "koe", category: "download").error("A download queue could not be settled before quitting.")
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private static func askBeforeQuitting(_ notice: QuitNotice) -> Bool {
        let alert = NSAlert()
        alert.messageText = "网络切换还没有结束"
        alert.informativeText = notice.text
        alert.addButton(withTitle: "继续处理")
        alert.addButton(withTitle: "仍要退出")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
