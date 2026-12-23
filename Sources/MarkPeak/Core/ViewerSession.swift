import AppKit
import Combine
import SwiftUI

/// 当前文件支持哪些通用操作，菜单和工具栏据此切换
struct ViewerCapabilities: OptionSet, Sendable {
    let rawValue: Int
    static let editable = Self(rawValue: 1 << 0)     // 可直接编辑保存
    static let searchable = Self(rawValue: 1 << 1)   // 支持 ⌘F 文内查找
    static let zoomable = Self(rawValue: 1 << 2)     // 支持 ⌘+ / ⌘- / ⌘0
    static let printable = Self(rawValue: 1 << 3)    // 支持 ⌘P
    static let hasOutline = Self(rawValue: 1 << 4)   // 支持 ⇧⌘O 目录
    static let convertToMD = Self(rawValue: 1 << 5)  // 支持一键转为 Markdown
}

final class ToastState: ObservableObject { @Published var message: String? }

/// 每个窗口一份：提示、快速打开和所在窗口，由外壳统一显示
@MainActor
final class ShellState: ObservableObject {
    @Published var quickOpenVisible = false
    /// 正把文件拖进窗口：松手后打开还是对比
    @Published var dropZone: FileDrop.Zone?
    let notice = ToastState()
    weak var window: NSWindow?
    var fileURL: URL?
    private var token = 0
    private static let all = NSHashTable<ShellState>.weakObjects()
    init() { Self.all.add(self) }
    /// 窗口自己的外壳。压缩包里嵌着的预览没有登记文件，不会被选中
    static func of(_ window: NSWindow?) -> ShellState? { window.flatMap { window in all.allObjects.first { $0.window === window && $0.isOuter } } }
    var isOuter = false

    /// keep：一直显示到下一条提示，用于耗时的操作
    func flash(_ message: String, keep: Bool = false) {
        token += 1
        let current = token
        withAnimation(.easeOut(duration: 0.18)) { notice.message = message }
        guard !keep else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self, self.token == current else { return }
            withAnimation(.easeIn(duration: 0.25)) { self.notice.message = nil }
        }
    }

    func toggleQuickOpen(for fileURL: URL?) {
        if quickOpenVisible { quickOpenVisible = false; return }
        guard FolderBrowser.shared.root(for: fileURL) != nil else {
            flash("请先保存文稿，或在「文件」菜单打开一个文件夹")
            return
        }
        quickOpenVisible = true
    }

    func present(_ error: Error) {
        guard !(error is CancellationError) else { return }
        let alert = NSAlert(error: error)
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}

/// 一个打开的文件。菜单、快捷键和工具栏只认这一组操作，不支持的由 capabilities 关掉
@MainActor
protocol ViewerSession: ObservableObject where ObjectWillChangePublisher == ObservableObjectPublisher {
    var kind: FileKind { get }
    var fileURL: URL? { get }
    var shell: ShellState { get }
    var capabilities: ViewerCapabilities { get }

    func showFind()
    func findNext()
    func findPrevious()
    func zoomIn()
    func zoomOut()
    func zoomReset()
    func printDocument()
    func toggleOutline()
    func convertToMarkdown()
    /// 从全文搜索结果打开：定位到那一处并标出查找的文字
    func reveal(_ target: OpenTarget, query: String)
}

extension ViewerSession {
    func showFind() {}
    func findNext() {}
    func findPrevious() {}
    func zoomIn() {}
    func zoomOut() {}
    func zoomReset() {}
    func printDocument() {}
    func toggleOutline() {}
    func convertToMarkdown() {}
    func reveal(_ target: OpenTarget, query: String) {}
    func flash(_ message: String) { shell.flash(message) }
}

/// 菜单看到的当前窗口。包一层是因为 FocusedObject 只能观察具体类型
@MainActor
final class ActiveViewer: ObservableObject {
    let session: any ViewerSession
    private var forward: AnyCancellable?

    init(_ session: some ViewerSession) {
        self.session = session
        forward = session.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    func can(_ capability: ViewerCapabilities) -> Bool { session.capabilities.contains(capability) }
}

extension View {
    /// 把会话接到菜单和外壳上。每个引擎的顶层视图调用一次
    func viewer(_ session: some ViewerSession) -> some View { modifier(ViewerRegistration(session)) }
}

private struct ViewerRegistration: ViewModifier {
    @StateObject private var active: ActiveViewer
    init(_ session: some ViewerSession) { _active = StateObject(wrappedValue: ActiveViewer(session)) }
    func body(content: Content) -> some View { content.focusedSceneObject(active) }
}
