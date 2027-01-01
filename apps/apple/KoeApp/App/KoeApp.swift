import KoeAppCore
import KoeAppUI
import SwiftUI

@main struct KoeApp: App {
    @NSApplicationDelegateAdaptor(AppQuitter.self) private var quitter
    @State private var model: AppModel
    @State private var card: CardModel
    @State private var network: NetworkSwitchModel

    init() {
        #if DEBUG
        if let result = KeychainCheck.run(arguments: ProcessInfo.processInfo.arguments) {
            print(result.line)
            exit(result.code)
        }
        #endif
        let model = AppModel(arguments: ProcessInfo.processInfo.arguments, place: .standard)
        _model = State(initialValue: model)
        _card = State(initialValue: CardModel.from(arguments: ProcessInfo.processInfo.arguments, app: model))
        let network = NetworkSwitchModel.from(arguments: ProcessInfo.processInfo.arguments, app: model)
        _network = State(initialValue: network)
        quitter.model = model
        quitter.network = network
    }

    var body: some Scene { KoeScenes(model: model, card: card, network: network, quitter: quitter) }
}
