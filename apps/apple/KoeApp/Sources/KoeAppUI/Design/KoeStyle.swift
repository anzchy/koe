import AppKit
import SwiftUI

// Turns the generated values into SwiftUI styles. Views use these and
// KoeTokens; tools/ci/design_tokens.py refuses bare values anywhere else.

struct KoeColorValue: Equatable, Sendable {
    let light: UInt32
    let dark: UInt32

    var nsColor: NSColor {
        NSColor(name: nil) { [self] appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            func channel(_ shift: UInt32) -> CGFloat { CGFloat(value >> shift & 0xFF) / 255 }
            return NSColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
        }
    }
    var color: Color { Color(nsColor: nsColor) }
}

enum KoeFont {
    static let detailTitle = Font.title2.weight(.semibold)
    static let body = Font.body
    static let listTitle = Font.system(size: KoeTokens.FontSize.listTitle, weight: .medium)
    static let listSubtitle = Font.system(size: KoeTokens.FontSize.listSubtitle).monospacedDigit()
    static let timestamp = Font.system(size: KoeTokens.FontSize.timestamp).monospacedDigit()
    static let symbol = Font.system(size: KoeTokens.FontSize.symbol)
    static let badgeSymbol = Font.system(size: KoeTokens.Size.badgeList * KoeTokens.Size.badgeSymbolRatio)
}

/// The line around a card, whose own color hardly differs from the page.
struct KoeCardBorder: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        RoundedRectangle(cornerRadius: KoeTokens.Radius.card)
            .strokeBorder(Self.color(contrast).color, lineWidth: KoeTokens.Size.hairline)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    static func color(_ contrast: ColorSchemeContrast) -> KoeColorValue {
        contrast == .increased ? KoeTokens.Palette.textSecondary : KoeTokens.Palette.track
    }
}

/// The one filled button a page may have. The system's filled style puts white
/// text on the lighter dark-mode blue, which the design rules out as unreadable.
struct KoePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(KoeFont.listTitle)
            .foregroundStyle(KoeTokens.Palette.accentOn.color)
            .padding(.horizontal, KoeTokens.Spacing.lg)
            .padding(.vertical, KoeTokens.Spacing.sm)
            .background(KoeTokens.Palette.accent.color, in: .rect(cornerRadius: KoeTokens.Radius.control))
            .opacity(isEnabled ? (configuration.isPressed ? KoeTokens.Opacity.pressed : 1) : KoeTokens.Opacity.disabled)
    }
}

enum KoeStyle {
    /// The second line of a row that can be selected. On the highlight only the system's own
    /// style is certain to be readable; anywhere else it is too pale for small text.
    static func rowSubtitle(isSelected: Bool) -> AnyShapeStyle {
        isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(KoeTokens.Palette.textSecondary.color)
    }
}

extension Text {
    /// For text that wraps and may name Wi-Fi. VoiceOver reads it as it was written.
    static func wrapping(_ words: String) -> Text { Text(words.keepingWiFiTogether).accessibilityLabel(words) }
}
