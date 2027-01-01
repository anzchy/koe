import AppKit
import KoeAppCore
import os

/// Lets the app finish with its downloads and its library before it quits.
@MainActor public final class AppQuitter: NSObject, NSApplicationDelegate {
    public var model: AppModel?
    public var network: NetworkSwitchModel?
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
        if let network, !network.canQuit, !(confirmsQuitting?() ?? Self.askBeforeQuitting()) {
            network.show()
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

    private static func askBeforeQuitting() -> Bool {
        let alert = NSAlert()
        alert.messageText = "网络切换还没有结束"
        alert.informativeText = "现在退出，koe 会停止传输并请录音卡关闭热点，但不会确认网络是否恢复。下次启动时会再提示。"
        alert.addButton(withTitle: "继续处理")
        alert.addButton(withTitle: "仍要退出")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
