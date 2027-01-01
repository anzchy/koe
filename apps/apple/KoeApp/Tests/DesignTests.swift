import AppKit
import SwiftUI
import Testing
@testable import KoeAppUI

@MainActor @Suite struct DesignTests {
    private func hex(_ color: NSColor, _ name: NSAppearance.Name) throws -> UInt32 {
        var result: UInt32?
        try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            guard let value = color.usingColorSpace(.sRGB) else { return }
            let parts = [value.redComponent, value.greenComponent, value.blueComponent].map { UInt32(($0 * 255).rounded()) }
            result = parts[0] << 16 | parts[1] << 8 | parts[2]
        }
        return try #require(result)
    }

    @Test func colorsFollowTheAppearance() throws {
        let color = KoeTokens.Palette.accent.nsColor
        #expect(try hex(color, .aqua) == 0x1F6FEB)
        #expect(try hex(color, .darkAqua) == 0x58A6FF)
        #expect(try hex(color, .accessibilityHighContrastDarkAqua) == 0x58A6FF)
    }

    private func contrast(_ first: UInt32, _ second: UInt32) -> Double {
        func luminance(_ value: UInt32) -> Double {
            let parts = [value >> 16 & 0xFF, value >> 8 & 0xFF, value & 0xFF].map { part -> Double in
                let level = Double(part) / 255
                return level <= 0.04045 ? level / 12.92 : pow((level + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
        }
        let pair = [luminance(first), luminance(second)].sorted()
        return (pair[1] + 0.05) / (pair[0] + 0.05)
    }

    @Test func primaryButtonTextIsReadableInBothAppearances() {
        let accent = KoeTokens.Palette.accent, text = KoeTokens.Palette.accentOn
        #expect(contrast(accent.light, text.light) >= 4.5)
        #expect(contrast(accent.dark, text.dark) >= 4.5)
    }

    // docs/design/design-style.md §3.4. The selected row keeps the system's own style.
    @Test func secondaryTextIsReadableOnEveryBackground() throws {
        let text = KoeTokens.Palette.textSecondary, palette = KoeTokens.Palette.self
        for background in [palette.bgCanvas, palette.bgSurface, palette.bgElevated, palette.bgSidebar] {
            #expect(contrast(text.light, background.light) >= 4.5 && contrast(text.dark, background.dark) >= 4.5)
        }
        for background in [NSColor.windowBackgroundColor, .textBackgroundColor, .controlBackgroundColor] {
            #expect(try contrast(text.light, hex(background, .aqua)) >= 4.5 && contrast(text.dark, hex(background, .darkAqua)) >= 4.5)
        }
    }

    @Test func columnsFitTheSmallestWindow() {
        let size = KoeTokens.Size.self
        #expect(size.sidebarMin + size.listMin + size.detailMin <= size.windowMinWidth)
        #expect(size.sidebarIdeal + size.listIdeal + size.detailIdeal <= size.windowWidth)
    }
}
