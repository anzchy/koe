import AVFAudio
import CoreAudio
import Darwin
import Foundation

/// Plays a file with the system's `AVAudioPlayer`, which reads the card's Ogg
/// Opus files without conversion and has playback rates built in.
///
/// Its calls are synchronous and may wait for the disk or the sound hardware, so
/// they run on a thread queue of their own. Files are only ever opened to read.
actor AudioFileEngine: PlaybackEngine {
    private let queue = DispatchSerialQueue(label: "com.anzchy.koe.playback", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let volume: Float
    private let hasOutput: @Sendable () -> Bool
    private let willOpen: (@Sendable () -> Void)?
    private var player: AVAudioPlayer?
    /// The last position known while playing, to tell the end from a failure.
    private var last: (position: TimeInterval, time: SuspendingClock.Instant)?

    /// Tests use volume 0, pretend that there is no output, or wait in `willOpen`.
    init(volume: Float = 1, hasOutput: @escaping @Sendable () -> Bool = { AudioFileEngine.hasDefaultOutput() },
         willOpen: (@Sendable () -> Void)? = nil) {
        self.volume = volume
        self.hasOutput = hasOutput
        self.willOpen = willOpen
    }

    /// Where the player stands, also when it is not playing.
    var location: TimeInterval? { player?.currentTime }

    func open(_ file: URL) throws -> TimeInterval {
        close()
        willOpen?()
        try Self.checkReadable(file)
        // A file with headers but no sound opens with a length of zero.
        guard let opened = try? AVAudioPlayer(contentsOf: file), opened.duration.isFinite, opened.duration > 0 else {
            throw PlaybackProblem.undecodable
        }
        opened.enableRate = true
        opened.volume = volume
        player = opened
        return opened.duration
    }

    func play(from position: TimeInterval, rate: Double) throws {
        guard let player else { throw PlaybackProblem.stopped }
        player.currentTime = position
        // Asked first, because starting without a device may fail late or not return.
        guard hasOutput() else {
            player.pause()
            last = nil
            throw PlaybackProblem.noOutput
        }
        player.rate = Float(rate)
        guard player.play() else { throw PlaybackProblem.noOutput }
        last = (position, .now)
    }

    func pause() -> PlaybackMoment {
        let moment = status()
        player?.pause()
        last = nil
        return moment
    }

    func setRate(_ rate: Double) {
        _ = status() // the time so far passed at the old rate
        player?.rate = Float(rate)
    }

    func status() -> PlaybackMoment {
        guard let player, let last else { return .interrupted }
        if player.isPlaying {
            let position = player.currentTime
            // At its end the system's player may keep saying that it plays (seen on macOS 27).
            if position >= player.duration {
                player.pause()
                self.last = nil
                return .ended
            }
            self.last = (position, .now)
            return .at(position)
        }
        // Or it has stopped and gone back to 0, so the place has to be worked out.
        let elapsed = last.time.duration(to: .now) / .seconds(1)
        return Self.hasEnded(last: last.position, elapsed: elapsed, rate: Double(player.rate), duration: player.duration) ? .ended : .interrupted
    }

    func close() {
        player?.stop()
        player = nil
        last = nil
    }

    /// Half a second covers the delay between the sound and its clock.
    static func hasEnded(last: TimeInterval, elapsed: TimeInterval, rate: Double, duration: TimeInterval) -> Bool {
        last + elapsed * rate >= duration - 0.5
    }

    static func hasDefaultOutput() -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown
    }

    /// The player reports every failure alike, so look first. Links, folders and
    /// pipes are not recordings; not waiting matters for a pipe without a writer.
    private static func checkReadable(_ file: URL) throws {
        let descriptor = Darwin.open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw errno == ENOENT ? PlaybackProblem.missing : .unreadable }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw PlaybackProblem.unreadable }
    }
}
