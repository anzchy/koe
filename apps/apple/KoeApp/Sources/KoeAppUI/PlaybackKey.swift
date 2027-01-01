import AppKit
import KoeAppCore
import SwiftUI

/// Decides when the space key belongs to the player.
@MainActor enum PlaybackKey {
    static func isPlainSpace(_ event: NSEvent) -> Bool {
        event.charactersIgnoringModifiers == " " && event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
    }

    /// Text takes the space as a character and a focused button is pressed by it.
    /// Lists and sliders have no use for it.
    static func usesSpace(_ responder: NSResponder?) -> Bool {
        switch responder {
        case is NSText: true
        case is NSTableView, is NSSlider: false
        default: responder is NSControl
        }
    }

    /// SwiftUI draws some controls itself; they are known only by their role.
    static func usesSpace(role: NSAccessibility.Role?) -> Bool {
        guard let role else { return false }
        return [.textField, .textArea, .comboBox, .button, .popUpButton, .menuButton, .checkBox, .radioButton, .disclosureTriangle, .link].contains(role)
    }
}

/// Listens for the space key in the window it is placed in. Sheets, such as the
/// title editor, and the settings are windows of their own and are left alone.
struct PlaybackKeyMonitor: NSViewRepresentable {
    let player: PlayerModel

    func makeNSView(context: Context) -> MonitorView { MonitorView(player) }
    func updateNSView(_ view: MonitorView, context: Context) {}

    final class MonitorView: NSView {
        private let player: PlayerModel
        private var monitor: Any?

        init(_ player: PlayerModel) {
            self.player = player
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil, PlaybackKey.isPlainSpace(event),
                  player.canPlay, !PlaybackKey.usesSpace(window.firstResponder) else { return false }
            let focused = window.accessibilityFocusedUIElement as? any NSAccessibilityProtocol
            guard !PlaybackKey.usesSpace(role: focused?.accessibilityRole()) else { return false }
            if !event.isARepeat { player.toggle() }
            return true
        }
    }
}
