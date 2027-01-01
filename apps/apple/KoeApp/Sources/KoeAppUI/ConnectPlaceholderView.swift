import KoeAppCore
import SwiftUI

/// Stands where the connection flow will be. It does not look for any device.
struct ConnectPlaceholderView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: KoeTokens.Spacing.lg) {
            Image(systemName: "sensor.tag.radiowaves.forward")
                .font(KoeFont.symbol)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(spacing: KoeTokens.Spacing.tight) {
                Text("连接录音卡").font(KoeFont.detailTitle).accessibilityAddTraits(.isHeader)
                Text("这个版本还不能连接录音卡，也不会搜索附近的设备。").font(KoeFont.body).foregroundStyle(.secondary)
            }
            Button("返回录音库", action: model.showLibrary).keyboardShortcut(.cancelAction)
        }
        .multilineTextAlignment(.center)
        .padding(KoeTokens.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
