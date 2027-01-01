/// Why the library cannot be shown. None of these is an empty library, and none
/// of them makes the app create a new one.
public enum LibraryProblem: Error, Hashable, Sendable, CaseIterable {
    case missing, replaced, damaged, inUse, noAccess, needsNewerApp
    /// The folder is there, but a file the library needs is not.
    case incomplete
    /// The saved location is unreadable, or a library exists without one.
    case placeUnknown
    /// Creation was never confirmed and the folder is not the planned library.
    /// Probably a first start that stopped halfway, but it may be another library.
    case unfinishedCreation
    /// koe itself still holds the library: a download could not be settled before closing it.
    case downloadNotFinished

    public enum Action: Sendable { case retry, showInFinder }

    public var title: String {
        switch self {
        case .missing: "找不到录音库"
        case .incomplete: "录音库里缺少文件"
        case .replaced: "这不是原来的录音库"
        case .damaged: "录音库已损坏"
        case .inUse: "录音库正被另一个程序使用"
        case .noAccess: "无法读取录音库"
        case .needsNewerApp: "这个录音库需要新版 koe"
        case .placeUnknown: "无法确定原来的录音库"
        case .unfinishedCreation: "录音库可能没有建完"
        case .downloadNotFinished: "上次下载还没有收尾"
        }
    }

    public var advice: String {
        switch self {
        case .missing: "请把录音库文件夹放回原处，然后重试。koe 不会新建空的录音库来代替它。"
        case .incomplete: "文件夹还在原处，但缺少录音库需要的文件。如果移动过里面的文件，请放回原处，然后重试。请保留其余文件。"
        case .replaced: "原位置的文件夹已经换过。请放回原来的文件夹，然后重试。"
        case .damaged: "koe 没有改动录音文件。请保留整个文件夹，不要移动或删除其中的文件。"
        case .inUse: "请先退出那个程序，然后重试。"
        case .noAccess: "可能没有访问权限，或者磁盘空间不足。请检查后重试。"
        case .needsNewerApp: "录音仍在原来的文件夹里。请更新 koe 后再打开。"
        case .placeUnknown: "为了不丢失已有的录音，koe 没有新建录音库。请保留文件夹里的所有文件。"
        case .unfinishedCreation: "可能是第一次新建时中断了。请先在访达中确认里面没有录音，再把这个文件夹移到别处，然后重试。"
        case .downloadNotFinished: "录音库还被 koe 自己的下载占用。已入库的录音不受影响。请稍等再重试；如果还是不行，请退出 koe，再重新打开。"
        }
    }

    /// The page's main button. Retrying stays possible in every case.
    public var action: Action {
        switch self {
        case .missing, .replaced, .inUse, .noAccess, .downloadNotFinished: .retry
        case .incomplete, .damaged, .needsNewerApp, .placeUnknown, .unfinishedCreation: .showInFinder
        }
    }
}
