import AppKit
import SwiftUI

/// Lets Esc and ⌘. decline a question whose default button already declines. A button of an
/// alert has one key only, and without a default button AppKit would give Return to the other.
/// Placed in the window that asks; listens only to the alert over it.
struct QuestionKeys: NSViewRepresentable {
    let isAsking: Bool
    let decline: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.decline = isAsking ? decline : nil }

    static func declines(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return event.charactersIgnoringModifiers == "\u{1B}" && modifiers.isEmpty
            || event.charactersIgnoringModifiers == "." && modifiers == .command
    }

    final class MonitorView: NSView {
        var decline: (() -> Void)?
        private(set) var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        /// An alert is a panel. Other sheets, such as the title editor, are not.
        private func handle(_ event: NSEvent) -> Bool {
            guard let decline, let window, let alert = event.window as? NSPanel, alert.sheetParent === window,
                  QuestionKeys.declines(event) else { return false }
            if !event.isARepeat { decline() }
            return true
        }
    }
}
