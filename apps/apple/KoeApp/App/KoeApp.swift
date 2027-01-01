import KoeAppCore
import KoeAppUI
import SwiftUI

@main struct KoeApp: App {
    @NSApplicationDelegateAdaptor(AppQuitter.self) private var quitter
    @State private var model: AppModel
    @State private var card = CardModel.from(arguments: ProcessInfo.processInfo.arguments)

    init() {
        #if DEBUG
        if let result = KeychainCheck.run(arguments: ProcessInfo.processInfo.arguments) {
            print(result.line)
            exit(result.code)
        }
        #endif
        let model = AppModel(arguments: ProcessInfo.processInfo.arguments, place: .standard)
        _model = State(initialValue: model)
        quitter.model = model
    }

    var body: some Scene { KoeScenes(model: model, card: card) }
}
