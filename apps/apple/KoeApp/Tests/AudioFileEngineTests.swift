import CryptoKit
import Darwin
import Foundation
import KoeDownload
import MediaPlayer
import Testing
@testable import KoeAppCore

/// The real system player with silent recordings. Nothing is audible: the
/// samples hold silence and the volume is 0. Opening and placing need no sound
/// output; the tests that play expect a clear refusal where there is none.
@Suite struct AudioFileEngineTests {
    private func sample(_ folder: TestFolder, seconds: Int) throws -> URL {
        let file = folder.url.appending(path: "silent-\(seconds).ogg")
        try SilentOgg.data(seconds: seconds).write(to: file)
        return file
    }

    private func problem(opening file: URL) async -> PlaybackProblem? {
        do { _ = try await AudioFileEngine(volume: 0).open(file); return nil } catch { return error as? PlaybackProblem }
    }

    @Test func theSampleIsAStreamTheLibraryWouldAccept() throws {
        let sample = SilentOgg.data(seconds: 5)
        try DownloadOgg.validate(sample)
        #expect(sample == SilentOgg.data(seconds: 5))
    }

    // Measured, and with a limit far above the 7 ms seen while developing.
    @Test func sixtyMinutesOpenQuicklyAndCanBePlacedAnywhere() async throws {
        let folder = try TestFolder(), file = try sample(folder, seconds: 3_600)
        defer { withExtendedLifetime(folder) {} }
        let engine = AudioFileEngine(volume: 0, hasOutput: { false }), clock = ContinuousClock()
        var length = 0.0
        let opening = try await clock.measure { length = try await engine.open(file) }
        #expect(abs(length - 3_600) < 0.1)
        var seeks: [Duration] = []
        for target in [0, 1_800, 3_598] as [TimeInterval] {
            // Placed first, then refused for want of sound output: no device is used.
            seeks.append(await clock.measure {
                await #expect(throws: PlaybackProblem.noOutput) { try await engine.play(from: target, rate: 1) }
            })
            let reached = try #require(await engine.location)
            #expect(abs(reached - target) < 0.05)
        }
        func milliseconds(_ time: Duration) -> String { String(format: "%.2f", time / .milliseconds(1)) }
        print("KOE_PLAYBACK_MEASURE seconds=3600 open_ms=\(milliseconds(opening)) seek_ms=\(seeks.map(milliseconds).joined(separator: ","))")
        #expect(opening < .seconds(5) && seeks.allSatisfy { $0 < .seconds(1) })
    }

    // The engine is stopped in the middle of opening. Were it on the main
    // thread, this test could not go on and the wait would run out.
    @MainActor @Test func openingLeavesTheMainThreadFree() async throws {
        let folder = try TestFolder(), file = try sample(folder, seconds: 5)
        defer { withExtendedLifetime(folder) {} }
        let (entries, entry) = AsyncStream.makeStream(of: Void.self), gate = DispatchSemaphore(value: 0)
        let engine = AudioFileEngine(volume: 0, willOpen: {
            #expect(!Thread.isMainThread)
            entry.yield()
            #expect(gate.wait(timeout: .now() + 20) == .success)
        })
        let player = PlayerModel(files: { _ in .file(file) }, engine: engine, controls: nil, pollInterval: nil)
        player.show(.synthetic("one"))
        for await _ in entries { break }
        #expect(player.phase == .opening)
        gate.signal()
        await player.settle()
        #expect(player.phase == .paused && player.duration.map { abs($0 - 5) < 0.1 } == true)
    }

    @Test func filesThatCannotBePlayedAreToldApart() async throws {
        let folder = try TestFolder(), good = try sample(folder, seconds: 5)
        func file(_ name: String, _ data: Data) throws -> URL {
            let url = folder.url.appending(path: name)
            try data.write(to: url)
            return url
        }
        #expect(await problem(opening: good) == nil)
        #expect(await problem(opening: folder.url.appending(path: "absent.ogg")) == .missing)
        #expect(try await problem(opening: file("empty.ogg", Data())) == .undecodable)
        #expect(try await problem(opening: file("text.ogg", Data("not a recording".utf8))) == .undecodable)
        #expect(try await problem(opening: file("container.ogg", SyntheticRecording.bytes)) == .undecodable)
        // Only the two header pages: the system opens it with a length of zero.
        #expect(try await problem(opening: file("header.ogg", SilentOgg.data(seconds: 5).prefix(200))) == .undecodable)
    }

    @Test func onlyAReadablePlainFileIsOpened() async throws {
        let folder = try TestFolder(), good = try sample(folder, seconds: 5)
        defer { withExtendedLifetime(folder) {} }
        let link = folder.url.appending(path: "link.ogg"), pipe = folder.url.appending(path: "pipe.ogg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: good)
        #expect(mkfifo(pipe.path, 0o600) == 0)
        #expect(await problem(opening: link) == .unreadable)
        #expect(await problem(opening: pipe) == .unreadable) // must not wait for a writer
        #expect(await problem(opening: folder.url) == .unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: good.path)
        #expect(await problem(opening: good) == .unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: good.path)
    }

    @Test func filesAreNeverChanged() async throws {
        let folder = try TestFolder(), good = try sample(folder, seconds: 5)
        let bad = folder.url.appending(path: "bad.ogg")
        try SyntheticRecording.bytes.write(to: bad)
        func state() throws -> [String] {
            try [good, bad].map { file in
                var info = stat()
                #expect(lstat(file.path, &info) == 0)
                let digest = SHA256.hash(data: try Data(contentsOf: file))
                return "\(digest) \(info.st_ino) \(info.st_mode) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
            } + folder.contents()
        }
        let before = try state(), engine = AudioFileEngine(volume: 0, hasOutput: { false })
        _ = try await engine.open(good)
        try? await engine.play(from: 2, rate: 1)
        #expect(await problem(opening: bad) == .undecodable)
        await engine.close()
        #expect(try state() == before)
    }

    @Test func withoutOutputPlayingIsRefusedAtOnce() async throws {
        let folder = try TestFolder(), engine = AudioFileEngine(volume: 0, hasOutput: { false })
        defer { withExtendedLifetime(folder) {} }
        _ = try await engine.open(sample(folder, seconds: 5))
        await #expect(throws: PlaybackProblem.noOutput) { try await engine.play(from: 0, rate: 1) }
    }

    /// What happened when a silent sample was played, or `nil` if there is no answer in time.
    private func played(_ seconds: Int, from start: TimeInterval, rate: Double, for time: Duration) async throws -> Result<PlaybackMoment, PlaybackProblem>? {
        let folder = try TestFolder(), file = try sample(folder, seconds: seconds)
        defer { withExtendedLifetime(folder) {} }
        return await within(.seconds(20)) {
            let engine = AudioFileEngine(volume: 0)
            do {
                _ = try await engine.open(file)
                try await engine.play(from: start, rate: rate)
                try await Task.sleep(for: time)
                let moment = await engine.status()
                await engine.close()
                return .success(moment)
            } catch {
                return .failure(error as? PlaybackProblem ?? .stopped)
            }
        }
    }

    @Test func playingMovesOnFromTheChosenPlace() async throws {
        let result = try #require(try await played(3_600, from: 1_800, rate: 2, for: .milliseconds(600)), "playing did not answer in time")
        print("KOE_PLAYBACK_OUTPUT middle=\(result)")
        guard AudioFileEngine.hasDefaultOutput() else { #expect(result == .failure(.noOutput)); return }
        guard case .success(.at(let position)) = result else { Issue.record("not playing: \(result)"); return }
        #expect(position > 1_800 && position < 1_830)
    }

    // Two seconds before the end of an hour: it can only end if it really moved there.
    @Test func playingNearTheEndReachesTheEnd() async throws {
        let result = try #require(try await played(3_600, from: 3_598, rate: 2, for: .seconds(4)), "playing did not answer in time")
        print("KOE_PLAYBACK_OUTPUT end=\(result)")
        #expect(result == (AudioFileEngine.hasDefaultOutput() ? .success(.ended) : .failure(.noOutput)))
    }

    @Test func aFinishedRecordingCanBePlayedAgain() async throws {
        guard AudioFileEngine.hasDefaultOutput() else { return } // refusal is checked above
        let folder = try TestFolder(), file = try sample(folder, seconds: 60)
        defer { withExtendedLifetime(folder) {} }
        let moments: [PlaybackMoment]? = await within(.seconds(20)) {
            let engine = AudioFileEngine(volume: 0)
            var moments: [PlaybackMoment] = []
            do {
                _ = try await engine.open(file)
                for start in [59.0, 10.0] {
                    try await engine.play(from: start, rate: 2)
                    try await Task.sleep(for: .milliseconds(1_500))
                    moments.append(await engine.status())
                }
            } catch {}
            await engine.close()
            return moments
        }
        let seen = try #require(moments, "playing did not answer in time")
        try #require(seen.count == 2)
        #expect(seen[0] == .ended)
        guard case .at(let position) = seen[1] else { Issue.record("not playing again: \(seen[1])"); return }
        #expect(position > 10 && position < 30)
    }

    // The end is asked for late: first the rate changes, then pause is pressed.
    @Test func theEndIsStillKnownAfterChangingTheRate() async throws {
        let folder = try TestFolder(), file = try sample(folder, seconds: 60)
        defer { withExtendedLifetime(folder) {} }
        let answer: Result<[PlaybackMoment], PlaybackProblem>? = await within(.seconds(20)) {
            let engine = AudioFileEngine(volume: 0)
            do {
                _ = try await engine.open(file)
                try await engine.play(from: 59, rate: 2)
                try await Task.sleep(for: .milliseconds(1_500))
                await engine.setRate(0.75)
                let moments = [await engine.status(), await engine.pause(), await engine.status()]
                await engine.close()
                return .success(moments)
            } catch {
                return .failure(error as? PlaybackProblem ?? .stopped)
            }
        }
        let result = try #require(answer, "playing did not answer in time")
        print("KOE_PLAYBACK_OUTPUT rate-after-end=\(result)")
        #expect(result == (AudioFileEngine.hasDefaultOutput() ? .success([.ended, .ended, .ended]) : .failure(.noOutput)))
    }
}

@Suite struct SystemMediaControlsTests {
    // Control Center is visible to people nearby and on a shared screen.
    @Test func theSystemIsToldNothingAboutTheRecordingButItsTimes() {
        let info = SystemMediaControls.info(NowPlaying(duration: 100, position: 20, rate: 1.5, isPlaying: true))
        #expect(Set(info.keys) == [MPMediaItemPropertyTitle, MPMediaItemPropertyPlaybackDuration, MPNowPlayingInfoPropertyElapsedPlaybackTime,
                                   MPNowPlayingInfoPropertyPlaybackRate, MPNowPlayingInfoPropertyDefaultPlaybackRate,
                                   MPNowPlayingInfoPropertyMediaType])
        #expect(info[MPMediaItemPropertyTitle] as? String == "koe 录音")
        #expect(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1.5)
        let paused = SystemMediaControls.info(NowPlaying(duration: 100, position: 20, rate: 1.5, isPlaying: false))
        #expect(paused[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)
    }
}
