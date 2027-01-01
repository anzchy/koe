// Diagnosis only, never merged: which ways to keep a sleep end the process when cancelled.
import Foundation
protocol Clocking: Sendable { func wait(_ duration: Duration) async throws }
struct Stored: Clocking { let sleep: @Sendable (Duration) async throws -> Void; func wait(_ d: Duration) async throws { try await sleep(d) } }
struct Direct: Clocking { func wait(_ d: Duration) async throws { try await ContinuousClock().sleep(for: d) } }
struct Quiet: Clocking { let pause: @Sendable (Duration) async -> Void; func wait(_ d: Duration) async throws { await pause(d) } }
func viaDefault(_ sleep: @escaping @Sendable (Duration) async throws -> Void = { try await ContinuousClock().sleep(for: $0) }) -> any Clocking { Stored(sleep: sleep) }
func viaTaskDefault(_ sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) -> any Clocking { Stored(sleep: sleep) }
actor Gate { func wait(_ d: Duration) async throws { try await ContinuousClock().sleep(for: d) } }
typealias Pause = @Sendable (Duration) async -> Void
@main struct Patterns {
    static func main() async {
        let gate = Gate()
        let pause: Pause = { try? await Task.sleep(for: $0) }
        let clockPause: Pause = { try? await ContinuousClock().sleep(for: $0) }
        let clocks: [String: any Clocking] = ["default-clock": viaDefault(), "default-task": viaTaskDefault(), "direct": Direct(),
            "injected-actor": Stored(sleep: { try await gate.wait($0) }), "pause-task": Quiet(pause: pause), "pause-clock": Quiet(pause: clockPause)]
        let clock = clocks[CommandLine.arguments[1]]!
        for round in 0..<400 {
            let tasks = (0..<8).map { _ in Task { do { try await clock.wait(.milliseconds(round % 3 == 0 ? 1 : 5_000)) } catch {} } }
            if round % 2 == 0 { await Task.yield() }
            for task in tasks { task.cancel() }
            for task in tasks { await task.value }
        }
        print("fine")
    }
}
