import Foundation
import Darwin
import KoeTestSupport

@main struct KoeCLI {
    static func main() async {
        guard CommandLine.arguments.count == 2 else {
            fail("Usage: KoeCLI contracts/p0/v1/receive.json", code: 2)
        }
        do {
            let contract = try ReceiveContract.load(from: URL(fileURLWithPath: CommandLine.arguments[1]))
            let results = await ContractReplay.run(contract)
            for result in results {
                let expected = result.expectedAcceptance ? "accept" : "reject"
                let observed = result.observedAcceptance ? "accept" : "reject"
                let detail = result.entryCount.map { "entries=\($0)" } ?? "reason=\(result.failure.map { String(describing: $0) } ?? "unclassified")"
                print("\(result.passed ? "PASS" : "FAIL") \(result.id) expected=\(expected) observed=\(observed) \(detail)")
            }
            let passed = results.filter { $0.passed }.count
            print("Lists: \(passed)/\(results.count) matched. Download/Ogg vectors: 44 deferred to ticket 04.")
            if passed != 9 { fail("Offline replay failed: list expectations did not match.", code: 1) }
        } catch {
            // Never print a file path, raw input, underlying error or credential material.
            fail("Offline replay failed: unreadable or invalid koe-p0-v1 contract.", code: 1)
        }
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(code)
    }
}
