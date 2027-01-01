import KoeAppCore
import KoeAppUI
import SwiftUI

@main struct KoeApp: App {
    @NSApplicationDelegateAdaptor(AppQuitter.self) private var quitter
    @State private var model: AppModel

    init() {
        let model = AppModel(arguments: ProcessInfo.processInfo.arguments, place: .standard)
        _model = State(initialValue: model)
        quitter.model = model
    }

    var body: some Scene { KoeScenes(model: model) }
}
