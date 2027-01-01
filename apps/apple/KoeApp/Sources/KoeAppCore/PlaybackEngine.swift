import Foundation

/// Where the sound is, as the engine last knew.
enum PlaybackMoment: Equatable, Sendable {
    case at(TimeInterval)
    /// Played to the end by itself. Stays the answer until the next start, opening or closing.
    case ended
    /// Stopped by itself before the end, or not playing at all.
    case interrupted
}

/// Plays one file at a time. `PlayerModel` holds the rules and calls it in order;
/// an engine only does the work, away from the main thread.
protocol PlaybackEngine: Sendable {
    /// Replaces the file that was open, also when this one fails. Silent. Returns the length in seconds.
    /// Throws a `PlaybackProblem`.
    func open(_ file: URL) async throws -> TimeInterval
    /// Starts, or moves while already playing. Throws a `PlaybackProblem`.
    func play(from position: TimeInterval, rate: Double) async throws
    /// Where it was when it paused.
    func pause() async -> PlaybackMoment
    func setRate(_ rate: Double) async
    func status() async -> PlaybackMoment
    func close() async
}

/// Why a recording cannot be played. The file is left as it is in every case.
public enum PlaybackProblem: Error, Hashable, Sendable, CaseIterable {
    case missing, unreadable, undecodable, libraryUnavailable
    case noOutput
    /// Playing stopped by itself before the end.
    case stopped

    public enum Action: Sendable { case reloadLibrary, retry }

    public var message: String {
        switch self {
        case .missing: "找不到这条录音的文件。请把文件放回录音文件夹，然后重新读取录音库。"
        case .unreadable: "无法读取这条录音的文件。请检查访问权限，然后重试。"
        case .undecodable: "这条录音的文件无法播放，可能不完整或已损坏。koe 没有改动它，可以在访达中查看。"
        case .libraryUnavailable: "暂时无法从录音库取得这条录音。请重新读取录音库。"
        case .noOutput: "没有可用的声音输出设备。请连接扬声器或耳机，然后重试。"
        case .stopped: "播放中途停止了。可以从停下的位置重试。"
        }
    }

    /// `nil` where only looking at the file helps. The page has a button for that anyway.
    public var action: Action? {
        switch self {
        case .missing, .libraryUnavailable: .reloadLibrary
        case .unreadable, .noOutput, .stopped: .retry
        case .undecodable: nil
        }
    }
}
