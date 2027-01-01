import KoeAppCore
import KoeAppUI
import SwiftUI

@main struct KoeApp: App {
    @State private var model = AppModel(.from(arguments: ProcessInfo.processInfo.arguments))
    @State private var card = CardModel.from(arguments: ProcessInfo.processInfo.arguments)

    #if DEBUG
    init() {
        guard let result = KeychainCheck.run(arguments: ProcessInfo.processInfo.arguments) else { return }
        print(result.line)
        exit(result.code)
    }
    #endif

    var body: some Scene { KoeScenes(model: model, card: card) }
}
