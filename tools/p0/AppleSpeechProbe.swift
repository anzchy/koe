// Local-only macOS probe. Default: model inventory only, no audio is opened.
// No microphone, model installation, cloud API, or transcript text logging.
import Foundation
import AVFoundation
import Speech
import CoreMedia
import Darwin

@available(macOS 26.0, *)
@main struct AppleSpeechProbe {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.isEmpty || args == ["--inventory"] ||
              (args.count == 2 && args[0] == "--authorized-file") else {
            print("Usage: probe --inventory | --authorized-file <approved-local-audio>")
            exit(2)
        }
        guard SpeechTranscriber.isAvailable else {
            print("BLOCKED: SpeechTranscriber unavailable on this environment")
            exit(3)
        }
        let installed = await SpeechTranscriber.installedLocales
        let chinese = installed.filter { $0.identifier.replacingOccurrences(of: "_", with: "-").hasPrefix("zh-CN") }
        print("SpeechTranscriber available=true; installed_zh_CN=\(!chinese.isEmpty)")
        guard let locale = chinese.first else {
            print("BLOCKED: no installed zh-CN model; no download attempted")
            exit(3)
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .timeIndexedTranscriptionWithAlternatives)
        let status = await AssetInventory.status(forModules: [transcriber])
        print("asset_status=\(status)")
        guard status == .installed else {
            print("BLOCKED: installed asset required; no download attempted")
            exit(3)
        }
        guard args.first == "--authorized-file" else {
            print("READY for an explicitly approved local file; no audio tested")
            return
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let clock = ContinuousClock()
        let start = clock.now
        do {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: args[1]))
            let duration = Double(file.length) / file.processingFormat.sampleRate
            guard duration >= 1800 else {
                print("BLOCKED: P0 long recording must be at least 1800 seconds")
                exit(4)
            }
            print("direct_AVAudioFile=true; seconds=\(duration); sample_rate=\(file.processingFormat.sampleRate); channels=\(file.processingFormat.channelCount)")
            let results = Task {
                var count = 0
                var characters = 0
                var lastEnd = 0.0
                for try await result in transcriber.results {
                    count += 1
                    characters += result.text.characters.count
                    lastEnd = max(lastEnd, CMTimeGetSeconds(CMTimeRangeGetEnd(result.range)))
                }
                return (count, characters, lastEnd)
            }
            // SIGINT cancels analysis without asking for microphone permissions.
            signal(SIGINT, SIG_IGN)
            let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            interrupt.setEventHandler { Task { await analyzer.cancelAndFinishNow() } }
            interrupt.resume()
            defer { interrupt.cancel() }
            do {
                if let end = try await analyzer.analyzeSequence(from: file) {
                    try await analyzer.finalizeAndFinish(through: end)
                } else {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                let (count, characters, lastEnd) = try await results.value
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                print("segments=\(count); characters=\(characters); last_end_seconds=\(lastEnd); elapsed=\(start.duration(to: clock.now)); peak_rss_bytes=\(usage.ru_maxrss)")
                print("Accuracy and cancellation require separate manual evaluation; no transcript saved")
            } catch {
                results.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } catch {
            // Do not echo a source URL, path, audio, or a system error payload.
            print("FAILED: local audio decode or analysis; no cloud fallback")
            exit(5)
        }
    }
}
