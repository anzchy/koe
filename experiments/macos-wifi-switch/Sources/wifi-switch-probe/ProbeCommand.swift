import Darwin
import Foundation
import WiFiSwitchCore

enum ProbeCommand {
    static func run(_ arguments: [String]) -> Int32 {
        let options: Options
        do { options = try Options(arguments: arguments) } catch {
            say("参数错误：\((error as? UsageError)?.description ?? "无法解析")")
            say(UsageError.help)
            return 2
        }
        guard let wifi = SystemWiFi(interface: options.interface) else {
            say("没有找到可用的 Wi-Fi 网卡。")
            return 2
        }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        say("macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        let shown = wifi.snapshot()
        planLines(shown, options: options).forEach(say)

        let environment = ProcessInfo.processInfo.environment
        let remote = environment["SSH_CONNECTION"] != nil || environment["SSH_TTY"] != nil
        let blockers = switchBlockers(shown, options: options, remoteSession: remote, interfaceCount: wifi.interfaceCount)
        if !blockers.isEmpty {
            say("现在不能切换：")
            blockers.forEach { say("  - \($0)") }
        }
        guard options.performSwitch else {
            say("以上只是计划，没有改变网络。真正切换须加 --switch。")
            return 0
        }
        guard blockers.isEmpty else { return 2 }
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            say("切换只能在终端里手动运行，不能用管道或重定向。")
            return 2
        }
        guard let target = prompt("卡热点名称（不显示）："), !target.isEmpty,
              let secret = prompt("卡热点密码（不显示）："), !secret.isEmpty else {
            say("没有输入完整，已取消。网络没有改变。")
            return 2
        }
        say("继续会中断通话、远程连接和云同步。输入 SWITCH 确认，其他输入取消：")
        guard readLine() == "SWITCH" else {
            say("已取消。网络没有改变。")
            return 2
        }
        // 确认之后才接管信号；此前按 Ctrl-C 会直接退出，网络尚未改变。
        let signals = Interruption()
        let report = SwitchSession(control: wifi, options: options, isCancelled: { signals.requested }, say: say)
            .run(shown: shown, target: target, secret: secret)
        report.lines.forEach(say)
        withExtendedLifetime(signals) {}
        return report.exitCode
    }

    private static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }

    /// 直接读终端且不回显；缓冲区用后清零（Swift 字符串副本无法保证清零）。
    private static func prompt(_ text: String) -> Secret? {
        var buffer = [CChar](repeating: 0, count: 256)
        defer { _ = buffer.withUnsafeMutableBytes { memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        return buffer.withUnsafeMutableBufferPointer { space -> Secret? in
            guard let base = space.baseAddress,
                  readpassphrase(text, base, space.count, RPP_ECHO_OFF | RPP_REQUIRE_TTY) != nil else { return nil }
            return Secret(String(cString: base))
        }
    }
}

/// Ctrl-C、终止和关闭窗口都只记下请求，由主流程恢复后退出。强制结束无法拦截。
final class Interruption: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    private var sources: [any DispatchSourceSignal] = []

    init() {
        for number in [SIGTSTP, SIGPIPE] { signal(number, SIG_IGN) }
        for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in self?.request() }
            source.resume()
            sources.append(source)
        }
    }

    var requested: Bool { lock.withLock { flag } }
    private func request() { lock.withLock { flag = true } }
}
