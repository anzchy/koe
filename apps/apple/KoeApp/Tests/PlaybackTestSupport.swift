import Foundation
import KoeDownload
@testable import KoeAppCore

/// An engine that makes no sound and opens no file. The test decides its answers.
actor FakeEngine: PlaybackEngine {
    enum Call: Equatable { case open(String), play(TimeInterval, Double), pause, rate(Double), close }

    private(set) var calls: [Call] = []
    private var moment = PlaybackMoment.at(0)
    private var openProblem: PlaybackProblem?
    private var playProblem: PlaybackProblem?
    /// A step that can be stopped halfway, to fix the order of events.
    enum Step { case open, play, pause }
    private var stepToHold: Step?
    private var held: CheckedContinuation<Void, Never>?
    private let length: TimeInterval

    init(length: TimeInterval = 100) { self.length = length }

    func answer(_ moment: PlaybackMoment) { self.moment = moment }
    func refuseOpening(_ problem: PlaybackProblem?) { openProblem = problem }
    func refusePlaying(_ problem: PlaybackProblem?) { playProblem = problem }
    func holdNext(_ step: Step) { stepToHold = step }
    var isHolding: Bool { held != nil }
    func release() {
        stepToHold = nil
        held?.resume()
        held = nil
    }
    /// Whether the last thing asked for was sound.
    var isSounding: Bool {
        calls.reduce(false) { sounding, call in
            switch call {
            case .play: true
            case .pause, .close, .open: false
            case .rate: sounding
            }
        }
    }

    private func wait(in step: Step) async {
        guard stepToHold == step else { return }
        stepToHold = nil
        await withCheckedContinuation { held = $0 }
    }

    func open(_ file: URL) async throws -> TimeInterval {
        calls.append(.open(file.lastPathComponent))
        await wait(in: .open)
        if let openProblem { throw openProblem }
        return length
    }
    func play(from position: TimeInterval, rate: Double) async throws {
        calls.append(.play(position, rate))
        await wait(in: .play)
        if let playProblem { throw playProblem }
        moment = .at(position)
    }
    func pause() async -> PlaybackMoment {
        calls.append(.pause)
        await wait(in: .pause)
        return moment
    }
    func setRate(_ rate: Double) { calls.append(.rate(rate)) }
    func status() -> PlaybackMoment { moment }
    func close() { calls.append(.close) }
}

@MainActor final class FakeControls: MediaControls {
    var onCommand: ((MediaCommand) -> Void)?
    private(set) var shown: NowPlaying?
    private(set) var updates = 0
    func update(_ playing: NowPlaying?) { shown = playing; updates += 1 }
}

/// Writes silent Ogg Opus in the form the card uses: 48 kHz, mono, pages of
/// 1.64 seconds. Every packet is the same 20 ms of digital silence, so the
/// stream is playable and carries nobody's voice. Made when needed, never stored.
enum SilentOgg {
    private static let preSkip = 312, packet: [UInt8] = [0xF8, 0xFF, 0xFE], packetFrames = 960, packetsPerPage = 82

    static func data(seconds: Int) -> Data {
        let frames = seconds * 48_000 + preSkip, packets = (frames + packetFrames - 1) / packetFrames
        var head = Array("OpusHead".utf8), tags = Array("OpusTags".utf8)
        head += [1, 1] as [UInt8] // version, one channel
        head += little(UInt64(preSkip), 2)
        head += little(48_000, 4)
        head += [0, 0, 0] as [UInt8] // no gain, plain mono
        tags += little(3, 4)
        tags += Array("koe".utf8)
        tags += little(0, 4)
        var stream = Data(page(flags: 2, frames: 0, number: 0, packets: [head]))
        stream.append(contentsOf: page(flags: 0, frames: 0, number: 1, packets: [tags]))
        var done = 0, number = 2
        while done < packets {
            let count = min(packetsPerPage, packets - done)
            done += count
            let isLast = done == packets
            stream.append(contentsOf: page(flags: isLast ? 4 : 0, frames: isLast ? frames : done * packetFrames, number: number,
                                           packets: Array(repeating: packet, count: count)))
            number += 1
        }
        return stream
    }

    /// Each packet here is shorter than 255 bytes and so takes one length byte.
    private static func page(flags: UInt8, frames: Int, number: Int, packets: [[UInt8]]) -> [UInt8] {
        var page = Array("OggS".utf8)
        page += [0, flags] as [UInt8]
        page += little(UInt64(frames), 8)
        page += little(0x4B4F_4531, 4) // stream number
        page += little(UInt64(number), 4)
        page += [0, 0, 0, 0, UInt8(packets.count)] as [UInt8] // room for the checksum
        for packet in packets { page.append(UInt8(packet.count)) }
        for packet in packets { page += packet }
        page.replaceSubrange(22..<26, with: little(UInt64(checksum(page)), 4))
        return page
    }

    private static func little(_ value: UInt64, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: value >> UInt64($0 * 8)) }
    }

    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index) << 24) { value, _ in value << 1 ^ (value & 0x8000_0000 == 0 ? 0 : 0x04C1_1DB7) }
    }
    private static func checksum(_ bytes: [UInt8]) -> UInt32 {
        bytes.reduce(0) { $0 << 8 ^ table[Int(($0 >> 24) ^ UInt32($1))] }
    }
}

/// The answer, or `nil` after the limit. A call that never returns is left
/// behind, so a machine with broken sound fails a test instead of hanging it.
func within<Value: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async -> Value) async -> Value? {
    let (answers, answer) = AsyncStream.makeStream(of: Value?.self)
    let working = Task.detached { answer.yield(await work()) }
    let waiting = Task.detached {
        try? await Task.sleep(for: limit)
        answer.yield(nil)
    }
    defer { working.cancel(); waiting.cancel() }
    for await first in answers { return first }
    return nil
}
