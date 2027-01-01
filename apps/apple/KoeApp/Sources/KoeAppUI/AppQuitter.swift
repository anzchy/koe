import AppKit
import KoeAppCore

/// Lets the app finish with its library before it quits.
@MainActor public final class AppQuitter: NSObject, NSApplicationDelegate {
    public var model: AppModel?
    public var network: NetworkSwitchModel?
    /// Tests answer the question here. Never set by the app.
    var confirmsQuitting: (() -> Bool)?

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if let network, !network.canQuit, !(confirmsQuitting?() ?? Self.askBeforeQuitting()) {
            network.show()
            return .terminateCancel
        }
        Task {
            await network?.endForQuit() // a transfer ends before the library it writes to closes
            await model.close()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Closing the window ends the app, but not in the middle of a switch.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { network?.canQuit ?? true }

    private static func askBeforeQuitting() -> Bool {
        let alert = NSAlert()
        alert.messageText = "网络切换还没有结束"
        alert.informativeText = "现在退出，koe 会停止传输并请录音卡关闭热点，但不会确认网络是否恢复。下次启动时会再提示。"
        alert.addButton(withTitle: "继续处理")
        alert.addButton(withTitle: "仍要退出")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
