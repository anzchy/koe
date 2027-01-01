import AppKit
import SwiftUI
import Testing
@testable import KoeAppCore
@testable import KoeAppUI

/// A real view in a window that is never shown.
@MainActor private final class OffscreenWindow {
    private let window: NSWindow
    private let controller: NSHostingController<AnyView>

    init(_ view: some View, width: CGFloat, height: CGFloat) {
        controller = NSHostingController(rootView: AnyView(view.environment(\.colorScheme, .light)))
        controller.sizingOptions = [] // the window decides, as when the user makes it small
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                          styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentViewController = controller
        window.setFrame(NSRect(x: 0, y: 0, width: width, height: height), display: false)
    }

    func close() {
        #expect(!window.isVisible)
        window.contentViewController = nil
        window.close()
    }

    var height: CGFloat { window.frame.height }

    /// Lets SwiftUI take over what has changed.
    func update() async {
        for _ in 0..<2 {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Gives up after a while, and when the test is cancelled.
    func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<200 where !Task.isCancelled {
            await update()
            if condition() { return true }
        }
        return condition()
    }

    func all<Found: NSView>(_ type: Found.Type) -> [Found] {
        func found(in view: NSView) -> [Found] { ((view as? Found).map { [$0] } ?? []) + view.subviews.flatMap(found) }
        return found(in: controller.view)
    }

    /// The three columns, in the coordinates of the window.
    var columns: NSRect? { all(NSSplitView.self).first.map { $0.convert($0.bounds, to: nil) } }

    func picture() throws -> Picture { try Picture(controller.view) }
}

/// What a view draws, two pixels for each point.
@MainActor private struct Picture {
    private static let scale = 2
    let width: Int, height: Int
    private let pixels: [UInt8]

    init(_ view: NSView) throws {
        width = Int(view.bounds.width) * Self.scale
        height = Int(view.bounds.height) * Self.scale
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        context.draw(try #require(rep.cgImage), in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = try #require(context.data)
        pixels = Array(UnsafeRawBufferPointer(start: data, count: width * height * 4))
    }

    private func channels(_ x: Int, _ y: Int) -> [Int] { (0..<3).map { Int(pixels[(y * width + x) * 4 + $0]) } }

    /// Whether an area of 3 × 3 points has this color. No stroke of small text is that wide,
    /// but the warning triangle is.
    func hasSymbol(_ color: KoeColorValue) -> Bool {
        let wanted = [16, 8, 0].map { Int(color.light >> $0 & 0xFF) }, side = 3 * Self.scale
        var above = [Int](repeating: 0, count: width) // rows of this color that end here
        for y in 0..<height {
            var run = 0
            for x in 0..<width {
                let isWanted = zip(channels(x, y), wanted).allSatisfy { abs($0 - $1) < 24 }
                above[x] = isWanted ? above[x] + 1 : 0
                run = above[x] >= side ? run + 1 : 0
                if run >= side { return true }
            }
        }
        return false
    }

    /// Where each line begins, in points from the left of an area at the bottom. Lines are
    /// separated by empty rows.
    func lineStarts(from left: CGFloat = 0, to right: CGFloat? = nil, lowest: CGFloat? = nil) -> [CGFloat] {
        let left = Int(left) * Self.scale, right = right.map { Int($0) * Self.scale } ?? width
        var starts: [Int] = [], current: Int?
        for y in (lowest.map { height - Int($0) * Self.scale } ?? 0)..<height {
            let background = channels(left, y)
            let first = (left..<right).first { x in zip(channels(x, y), background).contains { abs($0 - $1) > 60 } }
            if let first { current = min(current ?? first, first) } else if let found = current { starts.append(found); current = nil }
        }
        return (starts + [current].compactMap { $0 }).map { CGFloat($0 - left) / CGFloat(Self.scale) }
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct LayoutTests {
    private static let titleBar: CGFloat = 52
    private static let smallest = CGSize(width: KoeTokens.Size.windowMinWidth, height: KoeTokens.Size.windowMinHeight + titleBar)

    private struct Page {
        let app: AppModel
        let card: CardModel
        let network: NetworkSwitchModel
        let window: OffscreenWindow
    }

    private func page(_ arguments: [String]) async throws -> Page {
        let arguments = ["koe"] + arguments
        let app = AppModel(arguments: arguments, place: try TestFolder().place)
        let card = CardModel.from(arguments: arguments, app: app), network = NetworkSwitchModel.from(arguments: arguments, app: app)
        try #require(app.isDemo && card.isDemo && network.isDemo)
        await app.load()
        card.load()
        await card.settle()
        if card.connectedCard != nil { card.list.load(); await card.list.settle() }
        let window = OffscreenWindow(MainView(model: app, card: card, network: network, quitter: nil),
                                     width: Self.smallest.width, height: Self.smallest.height)
        await window.update()
        return Page(app: app, card: card, network: network, window: window)
    }

    private func strip(_ name: String) async throws -> OffscreenWindow {
        let app = AppModel(arguments: ["koe", "--demo=library", "--download=" + name], place: try TestFolder().place)
        let window = OffscreenWindow(DownloadStrip(model: app).frame(maxHeight: .infinity, alignment: .top), width: KoeTokens.Size.listIdeal, height: 200)
        await window.update()
        return window
    }

    // MARK: Nothing is taller than the window

    nonisolated private static let pages: [[String]] =
        // Below the library each of them is a strip. The card page shows the same in a scrolling column.
        DemoDownloads.names.filter { $0 != "use-bluetooth" }.map { ["--demo=library", "--download=" + $0] }
        + ["failed", "interrupted", "recovered"].map { ["--demo=connect", "--download=" + $0] }
        + DemoContent.problems.keys.sorted().map { ["--demo=" + $0] }
        + ["empty", "library", "playing", "paused", "file-missing", "undecodable"].map { ["--demo=" + $0] }
        + (["import", "idle", "scanning", "found", "key", "connecting"] + CardProblem.allCases.map(\.rawValue)).map { ["--demo=connect", "--card=" + $0] }
        + ["mixed", "empty", "incomplete", "timeout", "changed", "large", "clock", "unavailable"].map { ["--demo=connect", "--card=connected", "--list=" + $0] }

    @Test func everyPageFitsTheSmallestWindow() async throws {
        for arguments in Self.pages {
            let page = try await page(arguments)
            let isReady = await page.window.wait { page.window.columns != nil }
            if arguments == ["--demo=undecodable"] {
                let hasFailed = await page.window.wait { if case .failed = page.app.player.phase { true } else { false } }
                #expect(hasFailed)
                await page.window.update()
            }
            let columns = page.window.columns ?? .infinite
            #expect(isReady && columns.minY >= 0 && columns.maxY <= page.window.height, "\(arguments) \(columns)")
            page.window.close()
        }
    }

    // #115: the buttons were below the window. All three notes together are the tallest strip.
    @Test(arguments: [0, 2]) func stripIsCompletelyInsideTheWindow(recovered: Int) async throws {
        let page = try await page(["--demo=library", "--download=interrupted"])
        defer { page.window.close() }
        page.app.downloads.show(interrupted: page.app.downloads.interrupted, recovered: recovered)
        await page.window.update()
        let left = KoeTokens.Size.sidebarIdeal + KoeTokens.Spacing.xxs, width = KoeTokens.Size.listMin
        let size = CGSize(width: KoeTokens.Size.listIdeal, height: .infinity)
        let height = NSHostingController(rootView: DownloadStrip(model: page.app)).sizeThatFits(in: size).height
        let strip = OffscreenWindow(DownloadStrip(model: page.app).frame(maxHeight: .infinity, alignment: .bottom),
                                    width: size.width, height: height + Self.titleBar)
        defer { strip.close() }
        await strip.update()
        let wanted = try strip.picture().lineStarts(to: width, lowest: height)
        let shown = try page.window.picture().lineStarts(from: left, to: left + width, lowest: height)
        #expect(wanted.count >= (recovered == 0 ? 4 : 5) && shown.count == wanted.count, "\(shown) \(wanted)")
    }

    // MARK: The strip below the list

    @Test(arguments: ["receiving", "no-time", "wifi-receiving", "failed"])
    func everyLineOfTheStripStartsAtTheLeft(name: String) async throws {
        let window = try await strip(name)
        defer { window.close() }
        let starts = try window.picture().lineStarts().dropLast() // the buttons, whose edge is too faint to be seen here
        #expect(starts.count >= 2 && starts.allSatisfy { $0 < KoeTokens.Spacing.lg }, "\(starts)")
    }

    @Test(arguments: [("failed", true), ("hotspot-open", true), ("not-started", true), ("receiving", false), ("completed", false), ("partial", false)])
    func stripMarksOnlyWhatNeedsAttention(name: String, isMarked: Bool) async throws {
        let window = try await strip(name)
        defer { window.close() }
        #expect(try window.picture().hasSymbol(KoeTokens.Palette.warningGraphic) == isMarked)
    }

    // MARK: Words that stay together

    /// The same words need a third line if the name has to move to the second as a whole.
    @Test func wiFiIsNotBrokenAcrossLines() {
        func size(_ text: Text, width: CGFloat = .infinity) -> CGSize {
            NSHostingController(rootView: text.font(KoeFont.body)).sizeThatFits(in: CGSize(width: width, height: .infinity))
        }
        let start = "没有恢复。", width = size(Text(start + "Wi-")).width, character = size(Text("恢恢")).width - size(Text("恢")).width
        let rest = String(repeating: "恢", count: Int((width - size(Text("Fi")).width) / character))
        let line = size(Text(start)).height
        #expect((size(Text(start + "Wi-Fi" + rest), width: width).height / line).rounded() == 2)
        #expect((size(Text.wrapping(start + "Wi-Fi" + rest), width: width).height / line).rounded() == 3)
    }

    // MARK: Forms

    @Test(arguments: ["import", "key"]) func placeholderOfASecretStartsAtTheLeft(card: String) async throws {
        let page = try await page(["--demo=connect", "--card=" + card])
        defer { page.window.close() }
        #expect(await page.window.wait { !page.window.all(NSSecureTextField.self).isEmpty })
        #expect(page.window.all(NSSecureTextField.self).map(\.alignment).allSatisfy { $0 == .left || $0 == .natural })
    }

    private func login(_ name: String) async throws -> HotspotLoginModel {
        let run = try #require(DemoSwitches.steps[name]).run { _ in await Task.yield() }
        await run.begin()
        await run.model.login.settle()
        return run.model.login
    }

    @Test(arguments: [false, true]) func loginIsEnteredInVisibleFields(inSettings: Bool) async throws {
        let login = try await login("login-again")
        let view = HotspotLoginView(login: login, asksAtOnce: !inSettings)
        let window = OffscreenWindow(inSettings ? AnyView(Form { view }.formStyle(.grouped)) : AnyView(view.padding()), width: KoeTokens.Size.settingsWidth, height: 400)
        defer { window.close() }
        #expect(await window.wait { window.all(NSTextField.self).filter(\.isEditable).count == 2 })
        #expect(window.all(NSTextField.self).filter(\.isEditable).allSatisfy { $0.isBezeled || $0.isBordered })
    }

    @Test(arguments: [("unreadable", true), ("login-not-replaced", true), ("login-kept", false), ("login-replaced", false)])
    func loginProblemsHaveASymbol(name: String, isMarked: Bool) async throws {
        let window = OffscreenWindow(HotspotLoginView(login: try await login(name)).padding(), width: KoeTokens.Size.detailMin, height: 400)
        defer { window.close() }
        await window.update()
        #expect(try window.picture().hasSymbol(KoeTokens.Palette.errorText) == isMarked)
    }
}
