import Testing
@testable import KoeAppCore

@Suite struct AppStartTests {
    @Test(arguments: [[], ["koe"], ["koe", "-AppleInterfaceStyle", "Dark"], ["koe", "demo"], ["koe", "--demonstration"]])
    func startIsStandardWithoutTheDemoArgument(arguments: [String]) {
        #expect(AppStart.from(arguments: arguments) == .standard)
        #expect(!AppStart.standard.isDemo && AppStart.standard.recordings.isEmpty)
    }

    @Test func eachPageHasItsOwnDemoStart() {
        func start(_ page: String) -> AppStart { .from(arguments: ["koe", "--demo=" + page]) }
        #expect(start("empty") == AppStart(isDemo: true))
        #expect(start("connect") == AppStart(page: .card, isDemo: true))
        #expect(start("settings") == AppStart(opensSettings: true, isDemo: true))
        let library = start("library")
        #expect(library.isDemo && library.page == .library && !library.opensSettings)
        #expect(library.recordings.count > 1)
        #expect(Set(library.recordings.map(\.id)).count == library.recordings.count)
    }

    // A mistyped page must not fall through to the user's own library.
    @Test(arguments: ["--demo", "--demo=", "--demo=libary"])
    func unknownDemoPageStaysInDemoMode(argument: String) {
        #expect(AppStart.from(arguments: ["koe", argument]) == AppStart(isDemo: true))
    }

    // CI looks for this text in the Release app, where it must be absent.
    @Test func demoRecordingsCarryTheMarkerCheckedInReleaseBuilds() {
        #expect(DemoContent.marker == "koe-demo-content-synthetic-only")
        #expect(AppStart.from(arguments: ["--demo=library"]).recordings.allSatisfy { $0.id.hasPrefix(DemoContent.marker) })
    }
}
