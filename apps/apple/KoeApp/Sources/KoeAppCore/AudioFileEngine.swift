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
    private var tracker = PlaybackTracker()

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
        tracker.reset()
        player.currentTime = position
        // Asked first, because starting without a device may fail late or not return.
        guard hasOutput() else {
            player.pause()
            throw PlaybackProblem.noOutput
        }
        player.rate = Float(rate)
        guard player.play() else { throw PlaybackProblem.noOutput }
        tracker.begin(at: position, rate: rate, now: .now)
    }

    func pause() -> PlaybackMoment {
        let moment = status()
        player?.pause()
        tracker.pause()
        return moment
    }

    func setRate(_ rate: Double) {
        guard case .at = status() else { return } // the next start brings its own rate
        player?.rate = Float(rate)
        tracker.setRate(rate, now: .now)
    }

    func status() -> PlaybackMoment {
        guard let player else { return .interrupted }
        let moment = tracker.read(position: player.currentTime, isPlaying: player.isPlaying, duration: player.duration, now: .now)
        if case .at = moment { return moment }
        player.pause() // it may still say that it plays, and must not go on by itself
        return moment
    }

    func close() {
        player?.stop()
        player = nil
        tracker.reset()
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
