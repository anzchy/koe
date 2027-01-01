import KoeAppCore
import KoeAppUI
import SwiftUI

@main struct KoeApp: App {
    @State private var model = AppModel(.from(arguments: ProcessInfo.processInfo.arguments))

    var body: some Scene { KoeScenes(model: model) }
}
