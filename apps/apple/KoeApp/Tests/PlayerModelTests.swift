import Foundation
import Testing
@testable import KoeAppCore

/// The playback rules, with an engine that makes no sound.
@MainActor @Suite struct PlayerModelTests {
    private let engine = FakeEngine(), controls = FakeControls()
    private let first = Recording.synthetic("one"), second = Recording.synthetic("two")

    private func makePlayer(_ files: @escaping PlayerModel.Files = { .file(URL(filePath: "/synthetic/" + $0)) }) -> PlayerModel {
        PlayerModel(files: files, engine: engine, controls: controls, pollInterval: nil)
    }
    private func opened() async -> PlayerModel {
        let player = makePlayer()
        player.show(first)
        await player.settle()
        return player
    }
    private func playing(at position: TimeInterval = 0) async -> PlayerModel {
        let player = await opened()
        player.seek(to: position)
        player.play()
        await player.settle()
        return player
    }
    /// Playing at 30, but the engine is still busy starting, as with slow headphones.
    private func startingSlowly() async -> PlayerModel {
        let player = await opened()
        player.seek(to: 30)
        await engine.holdNext(.play)
        player.play()
        await engineIsHeld()
        return player
    }
    /// Gives up after a while, so broken code fails a test instead of hanging it.
    private func engineIsHeld() async {
        let limit = ContinuousClock.now.advanced(by: .seconds(10))
        while await !engine.isHolding {
            guard ContinuousClock.now < limit else { Issue.record("the engine was never asked"); return }
            await Task.yield()
        }
    }
    private func finish(_ player: PlayerModel) async {
        await engine.release()
        await player.settle()
    }

    @Test func selectingShowsTheLengthAndStaysSilent() async {
        let player = makePlayer()
        #expect(player.phase == .empty)
        player.show(first)
        #expect(player.phase == .opening)
        await player.settle()
        #expect(player.phase == .paused && player.position == 0 && player.duration == 100)
        #expect(await engine.calls == [.open("one")])
    }

    @Test func playAndPauseKeepThePosition() async {
        let player = await playing()
        #expect(player.phase == .playing)
        await engine.answer(.at(12))
        player.toggle()
        await player.settle()
        #expect(player.phase == .paused && player.position == 12)
        player.toggle()
        await player.settle()
        #expect(await engine.calls == [.open("one"), .play(0, 1), .pause, .play(12, 1)])
    }

    @Test func playPressedWhileOpeningStartsOnceOpenAndCanBeTakenBack() async {
        let player = makePlayer()
        player.show(first)
        player.toggle()
        #expect(player.isPlaying)
        await player.settle()
        #expect(player.phase == .playing)
        player.show(second)
        player.toggle()
        player.toggle()
        await player.settle()
        #expect(player.phase == .paused && !player.isPlaying)
    }

    @Test(arguments: [(50.0, -15.0, 35.0), (50, 15, 65), (5, -15, 0), (95, 15, 100)])
    func skippingStaysInsideTheRecording(start: TimeInterval, step: TimeInterval, expected: TimeInterval) async {
        let player = await opened()
        player.seek(to: start)
        player.skip(step)
        #expect(player.position == expected)
    }

    @Test func seekingWhilePausedIsSilentAndWhilePlayingGoesOn() async {
        let player = await opened()
        player.seek(to: 40)
        await player.settle()
        #expect(await engine.calls == [.open("one")])
        player.play()
        player.seek(to: 60)
        await player.settle()
        #expect(player.phase == .playing && player.position == 60)
        #expect(await engine.calls.last == .play(60, 1))
    }

    @Test func invalidPositionsAreIgnored() async {
        let player = await opened()
        player.seek(to: .nan)
        player.seek(to: .infinity)
        #expect(player.position == 0)
    }

    // Presses faster than the engine answers must add up.
    @Test func quickSkipsAddUp() async {
        let player = await playing(at: 10)
        for _ in 0..<3 { player.skip(15) }
        await player.settle()
        #expect(player.position == 55)
        #expect(await engine.calls.last == .play(55, 1))
    }

    @Test func onlyOfferedRatesAreUsedAndTheyStay() async {
        #expect(PlayerModel.rates == [0.75, 1, 1.25, 1.5, 2])
        let player = await opened()
        player.setRate(3)
        #expect(player.rate == 1)
        player.setRate(1.5)
        player.play()
        player.setRate(2)
        await player.settle()
        #expect(await engine.calls.last == .rate(2))
        player.show(second)
        player.play()
        await player.settle()
        #expect(player.rate == 2)
        #expect(await engine.calls.last == .play(0, 2))
    }

    @Test func selectingAnotherPausesRemembersAndDoesNotPlay() async {
        let player = await playing()
        await engine.answer(.at(42))
        player.show(second)
        await player.settle()
        #expect(player.phase == .paused && player.position == 0)
        #expect(await engine.calls == [.open("one"), .play(0, 1), .pause, .open("two")])
        #expect(await !engine.isSounding)
        player.show(first)
        await player.settle()
        #expect(player.phase == .paused && player.position == 42)
        #expect(await !engine.isSounding)
    }

    @Test func clearedSelectionPausesToo() async {
        let player = await playing()
        await engine.answer(.at(7))
        player.show(nil)
        await player.settle()
        #expect(player.phase == .empty && controls.shown == nil)
        #expect(await !engine.isSounding)
        player.show(first)
        await player.settle()
        #expect(player.position == 7)
    }

    // The first file is still opening when another recording is chosen.
    @Test func lateOpeningDoesNotReplaceTheNewSelection() async {
        let player = makePlayer()
        await engine.holdNext(.open)
        player.show(first)
        player.play()
        await engineIsHeld()
        player.show(second)
        await engine.release()
        await player.settle()
        #expect(player.recording?.id == "two" && player.phase == .paused)
        #expect(await engine.calls == [.open("one"), .open("two")])
    }

    // MARK: A late answer must not undo a move

    @Test func aMoveTheEngineHasNotMadeSurvivesPausing() async {
        let player = await startingSlowly()
        player.seek(to: 60)
        player.pause()
        await finish(player)
        #expect(player.phase == .paused && player.position == 60)
        #expect(await engine.calls == [.open("one"), .play(30, 1), .pause])
        player.play()
        await player.settle()
        #expect(await engine.calls.last == .play(60, 1))
    }

    @Test func aMoveTheEngineHasNotMadeSurvivesSwitching() async {
        let player = await startingSlowly()
        player.seek(to: 60)
        player.show(second)
        await finish(player)
        #expect(player.position == 0)
        player.show(first)
        await player.settle()
        #expect(player.phase == .paused && player.position == 60)
    }

    @Test func aMoveDuringPausingSurvivesSwitching() async {
        let player = await playing(at: 30)
        await engine.holdNext(.pause)
        player.pause()
        await engineIsHeld()
        player.seek(to: 80)
        player.show(second)
        await finish(player)
        player.show(first)
        await player.settle()
        #expect(player.position == 80)
    }

    // Once the engine has made the move, its own position is the exact one.
    @Test func afterAMoveWasMadePausingKeepsTheExactPlace() async {
        let player = await playing(at: 10)
        player.seek(to: 60)
        await player.settle()
        await engine.answer(.at(63))
        player.pause()
        await player.settle()
        #expect(player.position == 63)
    }

    @Test func aMoveInAnotherRecordingDoesNotMatter() async {
        let player = makePlayer()
        player.show(second)
        await player.settle()
        player.seek(to: 70) // never played from there
        player.show(first)
        await player.settle()
        player.play()
        await player.settle()
        await engine.answer(.at(42))
        player.show(second)
        await player.settle()
        #expect(player.position == 70)
        player.show(first)
        await player.settle()
        #expect(player.position == 42)
    }

    // MARK: The file is let go

    @Test func clearingTheSelectionClosesTheFileAfterKeepingThePlace() async {
        let player = await playing()
        await engine.answer(.at(7))
        player.show(nil)
        await player.settle()
        #expect(await engine.calls == [.open("one"), .play(0, 1), .pause, .close])
        player.show(first)
        await player.settle()
        #expect(player.position == 7)
    }

    @Test func aRecordingWithoutItsFileClosesTheOneBefore() async {
        let player = await opened()
        player.show(.synthetic("two", file: .missing))
        await player.settle()
        #expect(player.phase == .empty)
        #expect(await engine.calls == [.open("one"), .close])
    }

    // The list did not know yet that the second file is gone.
    @Test func aFileThatIsNotFoundClosesTheOneBefore() async {
        let player = makePlayer { $0 == "one" ? .file(URL(filePath: "/synthetic/one")) : .folder(URL(filePath: "/synthetic")) }
        player.show(first)
        await player.settle()
        player.show(second)
        await player.settle()
        #expect(player.phase == .failed(.missing))
        #expect(await engine.calls == [.open("one"), .close])
    }

    // MARK: The slider

    @Test func theHeldSliderMovesTheSoundWhenLetGo() async {
        let player = await playing(at: 30)
        player.hold(at: 70)
        #expect(player.shownPosition == 70 && player.position == 30)
        player.letGo()
        await player.settle()
        #expect(player.shownPosition == 70 && player.held == nil)
        #expect(await engine.calls.last == .play(70, 1))
    }

    // The slider disappears with the failure and never says that it was let go.
    @Test func aFailureWhileTheSliderIsHeldDoesNotLeaveItStuck() async {
        let player = await playing(at: 30)
        player.hold(at: 70)
        await engine.answer(.interrupted)
        await player.tick()
        #expect(player.phase == .failed(.stopped))
        player.retry()
        await player.settle()
        #expect(player.phase == .playing && player.shownPosition == 30)
        await engine.answer(.at(31))
        await player.tick()
        #expect(player.shownPosition == 31)
    }

    @Test func aNewTitleDoesNotInterrupt() async {
        let player = await playing()
        player.show(.synthetic("one", title: "新标题"))
        await player.settle()
        #expect(player.phase == .playing && player.recording?.title == "新标题")
        #expect(await engine.calls == [.open("one"), .play(0, 1)])
    }

    @Test func positionFollowsTheEngine() async {
        let player = await playing()
        await engine.answer(.at(3.5))
        await player.tick()
        #expect(player.position == 3.5 && player.phase == .playing)
    }

    @Test func atTheEndItStopsAndPlaysAgainFromTheStart() async {
        let player = await playing(at: 99)
        await engine.answer(.ended)
        await player.tick()
        #expect(player.phase == .paused && player.position == 100)
        player.play()
        await player.settle()
        #expect(player.phase == .playing && player.position == 0)
        #expect(await engine.calls.last == .play(0, 1))
    }

    @Test func playingAgainCountsFromTheStartAtOnce() async {
        let player = await opened()
        player.seek(to: 100)
        player.play()
        #expect(controls.shown == NowPlaying(duration: 100, position: 0, rate: 1, isPlaying: true))
        player.skip(15)
        await player.settle()
        #expect(player.phase == .playing && player.position == 15)
        #expect(await engine.calls.last == .play(15, 1))
    }

    // Play was pressed before the engine could say that it had reached the end.
    @Test func playingAgainBeforeTheEndIsKnownAlsoStartsOver() async {
        let player = await playing(at: 99)
        await engine.answer(.ended)
        player.pause()
        player.play()
        await player.settle()
        #expect(player.phase == .playing && player.position == 0)
        #expect(await engine.calls.last == .play(0, 1))
    }

    @Test func movingToTheEndWhilePlayingStops() async {
        let player = await playing(at: 50)
        player.seek(to: 100)
        await player.settle()
        #expect(player.phase == .paused && player.position == 100)
        #expect(await !engine.isSounding)
    }

    // The engine had already finished when pause was pressed.
    @Test func pausingAfterTheEndShowsTheEnd() async {
        let player = await playing(at: 99)
        await engine.answer(.ended)
        player.pause()
        await player.settle()
        #expect(player.phase == .paused && player.position == 100)
    }

    @Test func stoppingHalfwayIsReportedAndCanBeTriedAgainFromThere() async {
        let player = await playing(at: 30)
        await engine.answer(.interrupted)
        await player.tick()
        #expect(player.phase == .failed(.stopped) && controls.shown == nil)
        player.retry()
        await player.settle()
        #expect(player.phase == .playing && player.position == 30)
    }

    @Test func withoutSoundOutputItSaysSoAndKeepsThePosition() async {
        await engine.refusePlaying(.noOutput)
        let player = await playing(at: 30)
        #expect(player.phase == .failed(.noOutput))
        await engine.refusePlaying(nil)
        player.retry()
        await player.settle()
        #expect(player.phase == .playing && player.position == 30)
    }

    @Test(arguments: [PlaybackProblem.missing, .unreadable, .undecodable])
    func aFileThatCannotBeOpenedIsNamed(problem: PlaybackProblem) async {
        await engine.refuseOpening(problem)
        let player = await opened()
        #expect(player.phase == .failed(problem) && !player.canPlay)
        player.toggle()
        player.skip(15)
        await player.settle()
        #expect(player.phase == .failed(problem))
        #expect(await engine.calls == [.open("one")])
        await engine.refuseOpening(nil)
        player.retry()
        await player.settle()
        #expect(player.phase == .paused) // opened again, but not played
    }

    @Test func missingFilesAndLibraryProblemsAreToldApart() async {
        let cases: [(PlayerModel.Files, PlaybackProblem)] = [
            ({ _ in .folder(URL(filePath: "/synthetic")) }, .missing), ({ _ in nil }, .libraryUnavailable),
            ({ _ in throw LibraryProblem.noAccess }, .libraryUnavailable)
        ]
        for (files, problem) in cases {
            let player = makePlayer(files)
            player.show(first)
            await player.settle()
            #expect(player.phase == .failed(problem))
        }
        #expect(await engine.calls.isEmpty)
    }

    // The list already knows; the file is not touched until it is back.
    @Test(arguments: [Recording.File.missing, .needsReview]) func aDoubtfulFileIsNotOpened(file: Recording.File) async {
        let player = makePlayer()
        player.show(.synthetic("one", file: file))
        player.toggle()
        await player.settle()
        #expect(player.phase == .empty && !player.canPlay)
        #expect(await engine.calls.isEmpty)
        player.show(first)
        await player.settle()
        #expect(player.phase == .paused)
    }

    @Test func mediaKeysAreTakenOnlyAfterTheFirstPlay() async {
        let player = await opened()
        #expect(controls.shown == nil) // another app may be playing music
        player.setRate(1.5)
        player.play()
        await player.settle()
        #expect(controls.shown == NowPlaying(duration: 100, position: 0, rate: 1.5, isPlaying: true))
        player.show(second)
        await player.settle()
        #expect(controls.shown == NowPlaying(duration: 100, position: 0, rate: 1.5, isPlaying: false))
    }

    @Test func mediaCommandsControlTheCurrentRecording() async throws {
        let player = await playing(at: 20), send = try #require(controls.onCommand)
        send(.pause)
        await player.settle()
        #expect(player.phase == .paused)
        send(.play)
        send(.skip(15))
        await player.settle()
        #expect(player.phase == .playing && player.position == 35)
        send(.seek(80))
        send(.rate(1.25))
        send(.toggle)
        await player.settle()
        #expect(player.phase == .paused && player.position == 80 && player.rate == 1.25)
    }

    @Test func closingStopsTheSoundAndLeavesTheMediaKeys() async {
        let player = await playing()
        player.close()
        await player.settle()
        #expect(player.phase == .empty && controls.shown == nil)
        #expect(await engine.calls.last == .close)
    }
}

@Suite struct PlaybackTextTests {
    private let text = PlaybackText()

    @Test(arguments: [(0.0, "0:00"), (59.99, "0:59"), (2_892, "48:12"), (3_602.4, "1:00:02")])
    func timesAreRoundedDown(seconds: TimeInterval, expected: String) { #expect(text.clock(seconds) == expected) }

    @Test(arguments: [-1, -0.5, .nan, .infinity, -.infinity, .greatestFiniteMagnitude] as [TimeInterval])
    func impossibleTimesAreShownAsZero(seconds: TimeInterval) {
        #expect(text.clock(seconds) == "0:00")
        #expect(text.spoken(seconds, of: seconds) == "0秒，共0秒")
    }

    @Test func ratesAndSpokenPosition() {
        #expect(PlayerModel.rates.map(text.rate) == ["0.75×", "1×", "1.25×", "1.5×", "2×"])
        #expect(text.spoken(760, of: 2_892) == "12分40秒，共48分12秒")
        #expect(text.spoken(0, of: 3_600) == "0秒，共1小时")
    }

    @Test(arguments: PlaybackProblem.allCases) func eachProblemSaysWhatToDo(problem: PlaybackProblem) {
        #expect(problem.message.hasSuffix("。"))
        #expect(PlaybackProblem.allCases.filter { $0.message == problem.message }.count == 1)
        for word in ["Ogg", "Opus", "路径", "错误码", "！"] { #expect(!problem.message.contains(word)) }
    }
}
