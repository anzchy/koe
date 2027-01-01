import Foundation
import MediaPlayer

/// What the system shows. There is deliberately no title, name or date here:
/// Control Center can be seen by others, for example on a shared screen.
struct NowPlaying: Equatable, Sendable {
    var duration: TimeInterval
    var position: TimeInterval
    var rate: Double
    var isPlaying: Bool
}

enum MediaCommand: Equatable, Sendable { case play, pause, toggle, skip(TimeInterval), seek(TimeInterval), rate(Double) }

/// The media keys and Control Center. Tests use a stand-in.
@MainActor protocol MediaControls: AnyObject {
    var onCommand: ((MediaCommand) -> Void)? { get set }
    /// `nil` gives the media keys back.
    func update(_ playing: NowPlaying?)
}

/// Registers with the system at the first playback, not before.
@MainActor final class SystemMediaControls: MediaControls {
    var onCommand: ((MediaCommand) -> Void)?
    private var commands: [MPRemoteCommand] = []

    func update(_ playing: NowPlaying?) {
        if playing == nil, commands.isEmpty { return }
        if commands.isEmpty { register() }
        for command in commands { command.isEnabled = playing != nil }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = playing.map(Self.info)
        if let playing { center.playbackState = playing.isPlaying ? .playing : .paused } else { center.playbackState = .stopped }
    }

    nonisolated static func info(_ playing: NowPlaying) -> [String: Any] {
        [
            MPMediaItemPropertyTitle: "koe 录音",
            MPMediaItemPropertyPlaybackDuration: playing.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: playing.position,
            MPNowPlayingInfoPropertyPlaybackRate: playing.isPlaying ? playing.rate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: playing.rate,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue
        ]
    }

    private func register() {
        let center = MPRemoteCommandCenter.shared(), skip = PlayerModel.skipLength
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: skip)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: skip)]
        center.changePlaybackRateCommand.supportedPlaybackRates = PlayerModel.rates.map { NSNumber(value: $0) }
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .toggle }
        add(center.skipForwardCommand) { _ in .skip(skip) }
        add(center.skipBackwardCommand) { _ in .skip(-skip) }
        add(center.changePlaybackPositionCommand) { ($0 as? MPChangePlaybackPositionCommandEvent).map { MediaCommand.seek($0.positionTime) } }
        add(center.changePlaybackRateCommand) { ($0 as? MPChangePlaybackRateCommandEvent).map { MediaCommand.rate(Double($0.playbackRate)) } }
    }

    /// The system does not promise to call on the main thread.
    private func add(_ command: MPRemoteCommand, _ read: @escaping @Sendable (MPRemoteCommandEvent) -> MediaCommand?) {
        _ = command.addTarget { @Sendable [weak self] event in
            guard let action = read(event) else { return .commandFailed }
            Task { @MainActor [weak self] in self?.onCommand?(action) }
            return .success
        }
        commands.append(command)
    }
}
