import AppKit

/// A place to copy a password to, and to take it back from.
@MainActor protocol SecretPasteboard {
    /// Returns a number that changes with every later copy, by any app.
    func put(_ text: String) -> Int
    /// Does nothing if something else was copied since.
    func clear(ifStill count: Int)
}

/// The clipboard of this Mac. A copied password is not offered to the user's other devices
/// and is marked as secret and passing, which clipboard histories are asked to respect
/// (nspasteboard.org). An app that ignores the mark can still read it.
@MainActor struct SystemPasteboard: SecretPasteboard {
    func put(_ text: String) -> Int {
        let board = NSPasteboard.general
        let count = board.prepareForNewContents(with: .currentHostOnly)
        board.setString(text, forType: .string)
        for mark in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
            board.setString("", forType: NSPasteboard.PasteboardType(mark))
        }
        return count
    }

    func clear(ifStill count: Int) {
        guard NSPasteboard.general.changeCount == count else { return }
        NSPasteboard.general.clearContents()
    }
}
