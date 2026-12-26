import AppKit

/// 自己负责写盘的会话（PDF 批注、照片编辑、Excel 单元格）。
/// 文本文稿由系统的文稿体系保存，不用实现
@MainActor
protocol SavableSession: ViewerSession {
    var hasUnsavedChanges: Bool { get }
    /// 写回原文件
    func save() async throws
    /// 放弃修改
    func discardChanges()
}

/// 关窗口、退出应用和 ⌘S 时照顾到这些会话
@MainActor
enum UnsavedChanges {
    private struct Entry { weak var session: AnyObject?; var savable: (any SavableSession)? { session as? any SavableSession } }
    private static var entries: [Entry] = []
    private static var guards: [ObjectIdentifier: CloseGuard] = [:]
    private static var monitor: Any?

    static func track(_ session: any SavableSession) {
        entries.removeAll { $0.session == nil }
        guard !entries.contains(where: { $0.session === session }) else { return }
        entries.append(Entry(session: session))
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard isSave(event) else { return event }
                let window = event.windowNumber
                let handled = MainActor.assumeIsolated {
                    guard let found = UnsavedChanges.session(in: NSApp.window(withWindowNumber: window)), found.hasUnsavedChanges else { return false }
                    saveNow(found)
                    return true
                }
                return handled ? nil : event
            }
        }
    }

    /// 大写锁定时字母是大写，修饰键里也多一个标记
    nonisolated static func isSave(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command && event.charactersIgnoringModifiers?.lowercased() == "s"
    }

    static func session(in window: NSWindow?) -> (any SavableSession)? {
        guard let window else { return nil }
        return entries.compactMap(\.savable).first { $0.shell.window === window }
    }

    /// 会话的修改状态变化时调用：窗口标题显示“已编辑”，并拦截关闭
    static func update(_ session: any SavableSession) {
        track(session)
        guard let window = session.shell.window else { return }
        window.isDocumentEdited = session.hasUnsavedChanges
        // 窗口没走到这里就释放时，后来的窗口可能占用同一个地址，不能误当成已经拦截
        guards = guards.filter { $0.value.window != nil }
        let id = ObjectIdentifier(window)
        if session.hasUnsavedChanges {
            guard guards[id] == nil else { return }
            let created = CloseGuard(window)
            guards[id] = created
            window.delegate = created
        } else if let current = guards.removeValue(forKey: id) { current.restore() }
    }

    /// 会话刚接上窗口。在这之前就有的修改，补上标记和拦截
    static func attached(to window: NSWindow) {
        if let session = session(in: window), session.hasUnsavedChanges { update(session) }
    }

    static func saveNow(_ session: any SavableSession) {
        Task {
            do {
                try await session.save()
                update(session)
                session.shell.flash(session.hasUnsavedChanges ? "仍有未保存的修改" : "已保存")
            } catch { session.shell.present(error) }
        }
    }

    static var pending: [any SavableSession] { entries.compactMap(\.savable).filter(\.hasUnsavedChanges) }

    /// 退出前逐个询问。返回 true 时可以退出
    static func confirmAll() async -> Bool {
        for session in pending where session.hasUnsavedChanges { if await !confirm(session) { return false } }
        // 等待其他窗口保存期间，先前确认过的文稿可能又被编辑。
        return pending.isEmpty
    }

    /// 返回 true 表示可以关闭
    static func confirm(_ session: any SavableSession) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "要保存对「\(session.fileURL?.lastPathComponent ?? "")」的修改吗？"
        alert.informativeText = "不保存的话，修改会丢失。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "不保存").hasDestructiveAction = true
        let answer: NSApplication.ModalResponse
        if let window = session.shell.window { answer = await alert.beginSheetModal(for: window) } else { answer = alert.runModal() }
        switch answer {
        case .alertFirstButtonReturn:
            do {
                try await session.save()
                update(session)
                if session.hasUnsavedChanges { session.shell.flash("仍有未保存的修改，请再次保存"); return false }
                return true
            } catch { session.shell.present(error); return false }
        case .alertThirdButtonReturn: session.discardChanges(); update(session); return true
        default: return false
        }
    }
}

/// 只拦截关闭，其余消息原样交给系统的窗口代理
private final class CloseGuard: NSObject, NSWindowDelegate {
    private(set) weak var window: NSWindow?
    private weak var original: NSWindowDelegate?
    private var asking = false

    @MainActor init(_ window: NSWindow) {
        self.window = window
        original = window.delegate
    }
    @MainActor func restore() { if window?.delegate === self { window?.delegate = original } }

    override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || original?.responds(to: selector) == true }
    override func forwardingTarget(for selector: Selector!) -> Any? { original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let session = UnsavedChanges.session(in: sender), session.hasUnsavedChanges else { return original?.windowShouldClose?(sender) ?? true }
        guard !asking else { return false }
        asking = true
        Task { @MainActor in
            let close = await UnsavedChanges.confirm(session)
            asking = false
            if close { sender.performClose(nil) }
        }
        return false
    }
}
