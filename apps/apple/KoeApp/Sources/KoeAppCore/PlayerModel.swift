import Foundation
import Observation

/// The app's only player. It always belongs to the selected recording.
///
/// Calls take effect here at once and reach the engine one after another, so two
/// recordings can never sound together and the main thread never waits.
@MainActor @Observable public final class PlayerModel {
    typealias Files = @Sendable (Recording.ID) async throws -> RevealTarget?

    public enum Phase: Equatable, Sendable {
        /// Nothing is selected, or its file is known to be missing or doubtful.
        case empty
        case opening, paused, playing, failed(PlaybackProblem)
    }

    public nonisolated static let rates: [Double] = [0.75, 1, 1.25, 1.5, 2]
    public nonisolated static let skipLength: TimeInterval = 15

    public private(set) var recording: Recording?
    public private(set) var phase = Phase.empty { didSet { if case .failed = phase { failures += 1 } } }
    /// Counts the failures, because the same one can come again.
    private(set) var failures = 0
    public private(set) var position: TimeInterval = 0
    /// Where the slider is held. The sound moves when it is let go.
    public private(set) var held: TimeInterval?
    /// `nil` until the file is open.
    public private(set) var duration: TimeInterval?
    /// Stays when another recording is selected.
    public private(set) var rate = 1.0
    private var playsWhenOpen = false

    @ObservationIgnored private let files: Files
    @ObservationIgnored private let engine: any PlaybackEngine
    @ObservationIgnored private let controls: (any MediaControls)?
    @ObservationIgnored private let pollInterval: Duration?
    /// Where each recording was left. Kept until the app quits.
    @ObservationIgnored private var positions: [Recording.ID: TimeInterval]
    /// Changes with every opening: an answer for an older one is dropped.
    @ObservationIgnored private var visit = 0
    /// Changes with every move: a position read before it is dropped.
    @ObservationIgnored private var moves = 0
    /// Recordings moved to a place where the engine has not been yet. Until it
    /// has, what the engine says about them is older than the move.
    @ObservationIgnored private var unreached: Set<Recording.ID> = []
    @ObservationIgnored private var engineHasFile = false
    @ObservationIgnored private var hasPlayed = false
    @ObservationIgnored private var waiting = 0
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?

    /// Without `pollInterval` the position changes only through `tick`.
    init(files: @escaping Files, engine: any PlaybackEngine, controls: (any MediaControls)?,
         pollInterval: Duration? = .milliseconds(250), positions: [Recording.ID: TimeInterval] = [:]) {
        self.files = files
        self.engine = engine
        self.controls = controls
        self.pollInterval = pollInterval
        self.positions = positions
        controls?.onCommand = { [weak self] in self?.perform($0) }
    }

    /// Playing, or about to as soon as the file is open.
    public var isPlaying: Bool { phase == .playing || phase == .opening && playsWhenOpen }
    public var canPlay: Bool { phase == .opening || canMove }
    public var canMove: Bool { phase == .paused || phase == .playing }
    public var shownPosition: TimeInterval { held ?? position }

    // MARK: Controls

    /// Selecting another recording pauses this one and never starts to play.
    public func show(_ next: Recording?) {
        guard next?.id != recording?.id || next?.file != recording?.file else {
            recording = next // perhaps a new title
            return
        }
        if phase == .playing { stopEngine() }
        recording = next
        playsWhenOpen = false
        open()
    }

    public func toggle() { isPlaying ? pause() : play() }

    public func play() {
        switch phase {
        case .opening: playsWhenOpen = true
        case .paused: start()
        case .empty, .playing, .failed: break
        }
    }

    public func pause() {
        playsWhenOpen = false
        guard phase == .playing else { return }
        phase = .paused
        stopEngine()
        publish()
    }

    public func skip(_ seconds: TimeInterval) { seek(to: position + seconds) }

    public func seek(to target: TimeInterval) {
        guard canMove, let duration, target.isFinite else { return }
        place(at: min(max(target, 0), duration))
        if phase == .playing {
            if position < duration { startEngine() } else {
                phase = .paused
                enqueue { [engine] in _ = await engine.pause() }
            }
        }
        publish()
    }

    public func hold(at place: TimeInterval) { if canMove { held = place } }

    public func letGo() {
        guard let target = held else { return }
        held = nil
        seek(to: target)
    }

    public func setRate(_ rate: Double) {
        guard Self.rates.contains(rate) else { return }
        self.rate = rate
        if phase == .playing { enqueue { [engine] in await engine.setRate(rate) } }
        publish()
    }

    /// Opens the file again after a failure, and goes on if it had been playing.
    public func retry() {
        guard case .failed(let problem) = phase else { return }
        playsWhenOpen = problem == .noOutput || problem == .stopped
        open()
    }

    /// Ends playback for good. Quitting does not wait for the sound system.
    func close() {
        visit += 1
        recording = nil
        phase = .empty
        publish()
        enqueue { [engine] in await engine.close() }
    }

    /// Reads the position while playing.
    func tick() async {
        guard phase == .playing, waiting == 0 else { return }
        let visit = visit, moves = moves
        let moment = await engine.status()
        // Something happened in between; its own result counts.
        guard visit == self.visit, moves == self.moves, phase == .playing, waiting == 0 else { return }
        switch moment {
        case .at(let time): move(to: time)
        case .ended:
            move(to: duration ?? position)
            phase = .paused
            publish()
        case .interrupted: fail(.stopped)
        }
    }

    /// Waits until the engine has done everything asked of it. For tests.
    func settle() async { while waiting > 0 { await work?.value } }

    // MARK: Engine

    private func enqueue(_ step: @escaping @MainActor () async -> Void) {
        waiting += 1
        let previous = work
        work = Task {
            await previous?.value
            await step()
            waiting -= 1
        }
    }

    private func open() {
        visit += 1
        duration = nil
        held = nil // a slider that disappeared was never let go
        position = recording.flatMap { positions[$0.id] } ?? 0
        defer { publish() }
        guard let recording, recording.file == .present else {
            phase = .empty
            enqueue { [self] in await closeFile() }
            return
        }
        phase = .opening
        let id = recording.id, visit = visit
        enqueue { [self] in
            do {
                guard visit == self.visit else { return }
                let file = try await locate(id)
                guard visit == self.visit else { return }
                engineHasFile = false
                let length = try await engine.open(file)
                engineHasFile = true
                guard visit == self.visit else { return }
                duration = length
                move(to: positions[id] ?? 0)
                phase = .paused
                if playsWhenOpen { start() } else { publish() }
            } catch {
                guard visit == self.visit else { return }
                fail(error as? PlaybackProblem ?? .unreadable)
                await closeFile()
            }
        }
    }

    /// Lets go of the file of the recording before.
    private func closeFile() async {
        guard engineHasFile else { return }
        engineHasFile = false
        await engine.close()
    }

    private func locate(_ id: Recording.ID) async throws -> URL {
        let target: RevealTarget?
        do { target = try await files(id) } catch { throw PlaybackProblem.libraryUnavailable }
        switch target {
        case .file(let file): return file
        case .folder: throw PlaybackProblem.missing
        case nil: throw PlaybackProblem.libraryUnavailable
        }
    }

    private var isAtEnd: Bool { duration.map { position >= $0 } ?? false }

    private func start() {
        if isAtEnd { place(at: 0) }
        phase = .playing
        hasPlayed = true
        startEngine()
        poll()
        publish()
    }

    private func startEngine() {
        let visit = visit
        enqueue { [self] in
            guard visit == self.visit, phase == .playing, let id = recording?.id else { return }
            if isAtEnd { place(at: 0); publish() } // the pause before this found the end
            unreached.remove(id)
            do { try await engine.play(from: position, rate: rate) } catch {
                if visit == self.visit { fail(error as? PlaybackProblem ?? .stopped) }
            }
        }
    }

    /// Pauses the engine and keeps the exact place for the recording it was playing.
    private func stopEngine() {
        guard let id = recording?.id else { return }
        let length = duration
        enqueue { [self] in
            let reached: TimeInterval? = switch await engine.pause() {
            case .at(let time): time
            case .ended: length
            case .interrupted: nil
            }
            guard let reached, !unreached.contains(id) else { return }
            positions[id] = reached
            if recording?.id == id { move(to: reached); publish() }
        }
    }

    /// A move that was asked for, unlike one that the engine reports.
    private func place(at time: TimeInterval) {
        moves += 1
        if let id = recording?.id { unreached.insert(id) }
        move(to: time)
    }

    private func move(to time: TimeInterval) {
        position = min(max(time, 0), duration ?? time)
        if let id = recording?.id { positions[id] = position }
    }

    private func fail(_ problem: PlaybackProblem) {
        phase = .failed(problem)
        playsWhenOpen = false
        publish()
    }

    private func poll() {
        polling?.cancel()
        guard let pollInterval else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pollInterval)
                guard let self, phase == .playing, !Task.isCancelled else { return }
                await tick()
            }
        }
    }

    // MARK: Media keys and Control Center

    /// Only changes are sent; the system counts the seconds itself. Nothing is
    /// sent before the first play, so looking through the list does not take the
    /// media keys from another app.
    private func publish() {
        guard hasPlayed, canMove, let duration else { controls?.update(nil); return }
        controls?.update(NowPlaying(duration: duration, position: position, rate: rate, isPlaying: phase == .playing))
    }

    private func perform(_ command: MediaCommand) {
        switch command {
        case .play: play()
        case .pause: pause()
        case .toggle: toggle()
        case .skip(let seconds): skip(seconds)
        case .seek(let time): seek(to: time)
        case .rate(let rate): setRate(rate)
        }
    }
}
