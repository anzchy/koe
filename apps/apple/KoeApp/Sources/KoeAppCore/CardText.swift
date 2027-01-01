import Foundation

/// The wording for the card pages: the result first, then what to do.
public enum CardText {
    /// What is wrong with the format of an entry, or `nil` if it can be used.
    public static func formatHint(_ input: String) -> String? {
        guard CardSecret(input) == nil else { return nil }
        let count = input.trimmingCharacters(in: .whitespacesAndNewlines).count
        guard count == CardSecret.digits else { return "需要 \(CardSecret.digits) 位十六进制字符，现在是 \(count) 位。" }
        return "只能包含数字 0–9 和字母 A–F。"
    }
}

extension CardPhase {
    /// The short status for the sidebar, the settings and VoiceOver.
    public var status: String {
        switch self {
        case .idle, .choosing: "未连接"
        case .scanning: "正在扫描"
        case .enteringKey: "等待输入密钥"
        case .connecting: "正在连接"
        case .connected: "已连接"
        case .problem(let problem): problem.title
        }
    }
}

extension CardProblem {
    public var title: String {
        switch self {
        case .bluetoothOff: "蓝牙已关闭"
        case .permissionDenied: "koe 没有蓝牙权限"
        case .notFound: "没找到录音卡"
        case .scanNotStarted: "扫描没有完成"
        case .wrongKey: "密钥与这张卡不匹配"
        case .timeout: "连接超时"
        case .notVerified: "录音卡没有通过验证"
        case .notConnected: "没有连上录音卡"
        case .interrupted: "连接意外断开"
        case .unverifiedFirmware: "这个固件版本尚未验证"
        case .differentCard: "这不是之前的那张录音卡"
        case .keychainUnreadable: "读不到本机钥匙串"
        case .unknown: "没有完成连接"
        case .listTimeout: "读取清单超时"
        case .listUnreadable: "读到的清单有错"
        }
    }

    public var note: String {
        switch self {
        case .bluetoothOff: "打开蓝牙后，回到这里重新扫描。"
        case .permissionDenied: "在系统设置中允许 koe 使用蓝牙，再回到这里重新扫描。"
        case .notFound: "请关闭“得到”App，等卡上白灯闪烁后再试。"
        case .scanNotStarted: "蓝牙没有正常响应，还不能确定附近有没有录音卡。请重新扫描。"
        case .wrongKey: "录音卡拒绝了这个密钥。请核对后重新输入。"
        case .timeout: "录音卡没有及时回应，原因还不能确定。请把卡靠近 Mac 再试；如果一直这样，请在设置中核对传输层配置。"
        case .notVerified: "收到的回应无法确认，原因还不能确定。请重新连接；如果一直这样，请在设置中核对传输层配置。"
        case .notConnected: "原因还不能确定。请关闭“得到”App，把卡靠近 Mac 再试。"
        case .interrupted: "原因还不能确定。请确认录音卡有电并在附近，再重新连接。"
        case .unverifiedFirmware: "koe 还不支持连接它，也没有发送密钥。"
        case .differentCard: "设备编号与保存的不一致，已停止连接。保存的密钥没有改动。"
        case .keychainUnreadable: "请确认登录钥匙串已解锁，并允许 koe 读取，再重试。"
        case .unknown: "原因还不能确定。请重新扫描后再试。"
        case .listTimeout: "录音卡没有及时回应，连接已经断开，清单没有读完。请把卡靠近 Mac，再重新连接。"
        case .listUnreadable: "录音卡的回应不完整或无法识别，连接已经断开。卡上的录音没有改动。请把卡靠近 Mac，再重新连接。"
        }
    }

    public var action: CardAction {
        switch self {
        case .bluetoothOff: .openBluetoothSettings
        case .permissionDenied: .openPrivacySettings
        case .notFound, .scanNotStarted, .unknown: .scanAgain
        case .wrongKey: .editKey
        case .timeout, .notVerified, .notConnected, .interrupted, .listTimeout, .listUnreadable: .reconnect
        case .unverifiedFirmware, .differentCard: .chooseAnother
        case .keychainUnreadable: .readAgain
        }
    }

    public var button: String {
        switch action {
        case .openBluetoothSettings, .openPrivacySettings: "打开设置"
        case .scanAgain: "重新扫描"
        case .editKey: "修改密钥"
        case .reconnect: "重新连接"
        case .chooseAnother: "选择其他录音卡"
        case .readAgain: "重试"
        }
    }
}

extension CardNotice {
    public var text: String {
        switch self {
        case .transportSaved: "传输层配置已存入本机钥匙串。"
        case .transportNotSaved: "传输层配置没有保存。请确认登录钥匙串已解锁，再导入一次。"
        case .keySaved: "密钥已存入本机钥匙串，下次连接不用重新输入。"
        case .keyReplaced: "新密钥已通过验证，并替换了原来的密钥。"
        case .keyNotSaved: "已连接，但密钥没能存入钥匙串。这次可以继续使用，下次需要重新输入。"
        case .newKeyNotSaved: "已用新密钥连接，但没能存入钥匙串。钥匙串里仍是原来的密钥。"
        case .oldKeyKept: "原来保存的密钥没有改动。"
        case .disconnected: "已断开录音卡。"
        case .downloadEnded: "下载已结束。要继续下载，请重新连接录音卡。"
        }
    }

    /// The same when it is read only after the connection has ended.
    var textWhenOver: String {
        switch self {
        case .keyNotSaved: "密钥没能存入钥匙串，下次连接需要重新输入。"
        case .newKeyNotSaved: "新密钥没能存入钥匙串。钥匙串里仍是原来的密钥。"
        default: text
        }
    }

    public var isWarning: Bool { [.transportNotSaved, .keyNotSaved, .newKeyNotSaved].contains(self) }
}

extension CardMoment {
    /// "Connected" waits for the keychain's answer, so that both are one sentence.
    private var isUndecided: Bool { isSavingKey && isConnected }
    private var isConnected: Bool { if case .connected = phase { true } else { false } }
    /// The list is read from the card at once, and what it says must not cut this off.
    public var isImportant: Bool { isConnected || hasFailed || notice?.isWarning == true }
    private var hasFailed: Bool { if case .problem = phase { true } else { false } }

    /// The same for what is read when `earlier` has become this.
    public func isImportant(after earlier: CardMoment) -> Bool { isImportant || missedAnswer(after: earlier)?.isWarning == true }

    /// What VoiceOver reads when `earlier` has become this, or `nil`.
    public func announcement(after earlier: CardMoment) -> String? {
        let parts = [missedAnswer(after: earlier)?.textWhenOver, news(after: earlier)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined()
    }

    /// The keychain has answered since `earlier`, and something else has taken the place of that
    /// already: between two updates of a view only the last state is seen.
    private func missedAnswer(after earlier: CardMoment) -> CardNotice? {
        guard let answer, answer != earlier.answer, notice == nil || answer.number != notices else { return nil }
        return answer.notice
    }

    private func news(after earlier: CardMoment) -> String? {
        let notice = notices == earlier.notices ? nil : notice
        // A download uses up the connection, and tells how that ended. It does not tell what
        // the keychain has answered meanwhile.
        if isDownloading || earlier.isDownloading { return notice == .downloadEnded ? nil : notice?.text }
        guard !isUndecided else { return nil }
        let isNewPhase = phase != earlier.phase || earlier.isUndecided
        guard isNewPhase, notice?.namesTheConnection != true else { return notice?.text }
        return [phase == .choosing ? "请选择录音卡" : phase.status, notice?.text].compactMap { $0 }.joined(separator: "。")
    }
}

extension CardNotice {
    var isFromKeychain: Bool {
        [.transportSaved, .transportNotSaved, .keySaved, .keyReplaced, .keyNotSaved, .newKeyNotSaved].contains(self)
    }
    /// Its text already says whether there is a connection.
    fileprivate var namesTheConnection: Bool { [.keyNotSaved, .newKeyNotSaved, .disconnected, .downloadEnded].contains(self) }
}

extension CardEditLock {
    public var text: String {
        switch self {
        case .busy: "正在扫描或连接录音卡，现在不能更换。可以先在“连接状态”里取消。"
        case .downloading: "正在下载，现在不能更换。下载结束后就可以。"
        case .reading: "正在读取本机钥匙串，读完才能更换。"
        case .unreadable: "读不到本机钥匙串，现在不能更换。请先处理“连接状态”里的提示。"
        case .noTransport: "还没有传输层配置。请先导入，再更换密钥。"
        }
    }
}
