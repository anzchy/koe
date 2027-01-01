import Testing
@testable import KoeAppCore

@Suite struct AppStartTests {
    @Test(arguments: [[], ["koe"], ["koe", "-AppleInterfaceStyle", "Dark"], ["koe", "demo"], ["koe", "--demonstration"]])
    func startIsStandardWithoutTheDemoArgument(arguments: [String]) {
        #expect(AppStart.from(arguments: arguments) == .standard)
        #expect(DemoContent.library(arguments: arguments) == nil)
        #expect(!AppStart.standard.isDemo)
    }

    @Test func pagesHaveTheirOwnDemoStart() {
        func start(_ page: String) -> AppStart { .from(arguments: ["koe", "--demo=" + page]) }
        #expect(start("empty") == AppStart(isDemo: true))
        #expect(start("library") == AppStart(isDemo: true))
        #expect(start("connect") == AppStart(page: .card, isDemo: true))
        #expect(start("settings") == AppStart(opensSettings: true, isDemo: true))
    }

    // Also a mistyped page must never reach the user's own library.
    @MainActor @Test(arguments: ["--demo", "--demo=", "--demo=libary", "--demo=empty", "--demo=library", "--demo=many",
                                 "--demo=connect", "--demo=settings", "--demo=missing"])
    func demoCreatesNothing(argument: String) async throws {
        let folder = try TestFolder(), model = AppModel(arguments: ["koe", argument], place: folder.place)
        #expect(model.isDemo)
        await model.library.load()
        #expect(model.library.state != .loading)
        await model.close()
        #expect(try folder.contents().isEmpty)
    }

    @MainActor @Test func everyProblemCanBeLookedAt() async throws {
        #expect(Set(DemoContent.problems.values) == Set(LibraryProblem.allCases))
        for (page, problem) in DemoContent.problems {
            let model = LibraryModel(try #require(DemoContent.library(arguments: ["--demo=" + page])))
            await model.load()
            #expect(model.state == .failed(problem))
        }
    }

    // CI looks for this text in the Release app, where it must be absent.
    @Test func demoRecordingsCarryTheMarkerCheckedInReleaseBuilds() async throws {
        #expect(DemoContent.marker == "koe-demo-content-synthetic-only")
        let library = try await #require(DemoContent.library(arguments: ["--demo=library"])).recordings()
        #expect(library.allSatisfy { $0.id.hasPrefix(DemoContent.marker) })
        #expect(Set(library.map(\.id)).count == library.count)
        #expect(Set(library.map(\.file)) == [.present, .missing, .needsReview])
        #expect(try await #require(DemoContent.library(arguments: ["--demo=many"])).recordings().count == 1_000)
    }

    @Test func demoTitleCanBeChanged() async throws {
        let library = try #require(DemoContent.library(arguments: ["--demo=library"]))
        let id = try #require(try await library.recordings().first).id
        try await library.setTitle("合成标题", for: id)
        #expect(try await library.recordings().first { $0.id == id }?.title == "合成标题")
    }
}
