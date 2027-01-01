// A second process for the tests: it downloads from a simulated card into an isolated
// library, says so, and waits to be killed. Arguments: the library, its location file, the
// card's serial, and each recording as name|time|size. Debug only, like the simulated card.
#if DEBUG
import Foundation
import KoeProtocol
@testable import KoeAppCore

private struct NoSleepBlocking: IdleSleepBlocking {
    func hold() {}
    func release() {}
}

private func entry(_ text: String) -> RecordingEntry? {
    let parts = text.split(separator: "|").map(String.init)
    guard parts.count == 3, let size = UInt64(parts[2]) else { return nil }
    return RecordingEntry(index: "1", originalName: parts[0], recordedTime: parts[1], byteCount: size)
}

@MainActor private func download(_ arguments: [String]) async -> Bool {
    guard arguments.count > 4 else { return false }
    let place = LibraryPlace(directory: URL(filePath: arguments[1]), recordFile: URL(filePath: arguments[2]))
    let app = AppModel(.standard, place: place, controls: nil, sleep: NoSleepBlocking())
    let key = String(repeating: "11", count: 16), transport = String(repeating: "22", count: 16)
    var simulated = DemoCard(name: "Get-Synthetic", prefix: 0x11, serial: arguments[3], key: key, transport: transport)
    simulated.recordings = DemoRecordings(entries: arguments.dropFirst(4).compactMap(entry))
    let radio = DemoRadio(cards: [simulated])
    await radio.update { $0.transfer = .stalls(after: 10) }
    let card = CardModel(radio: radio, store: MemoryCredentialStore(), library: app.cardCopies, candidates: app.downloads.candidates)
    card.load()
    await card.settle()
    card.importTransport(transport)
    await card.settle()
    await app.library.load()
    card.scan()
    await card.settle()
    card.connectSelected()
    await card.settle()
    card.submitKey(key)
    await card.settle()
    card.list.load()
    await card.list.settle()
    card.list.selectAllNew()
    app.downloads.start(from: card)
    while app.downloads.progress.received != 10 {
        guard case .running = app.downloads.phase else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    print("DOWNLOADING")
    fflush(stdout)
    // The test kills this process. The limit is for a test that has died itself.
    try? await Task.sleep(for: .seconds(60))
    return false
}

exit(await download(CommandLine.arguments) ? 0 : 1)
#endif
