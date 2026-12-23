import AppKit
import SwiftUI
import WebKit

/// 所有文件共用的外壳：文件夹侧栏、快速打开、提示和窗口标签页
struct WorkspaceShell<Content: View>: View {
    let fileURL: URL?
    @ObservedObject var shell: ShellState
    var toastInset: CGFloat = 0
    @ViewBuilder let content: Content
    @ObservedObject private var browser = FolderBrowser.shared
    @AppStorage("folderSidebarWidth") private var sidebarWidth = 230.0
    @State private var width: CGFloat = 1000

    /// 窗口很窄时先保证正文宽度，侧栏自动收起，拉宽后恢复
    static func sidebarFits(window: CGFloat, sidebar: CGFloat) -> Bool { window - sidebar >= 420 }

    var body: some View {
        HStack(spacing: 0) {
            if browser.sidebarVisible, Self.sidebarFits(window: width, sidebar: sidebarWidth) { sidebar }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) { ToastView(notice: shell.notice).padding(.bottom, toastInset) }
        }
        .background(GeometryReader { geometry in Color.clear.onChange(of: geometry.size.width, initial: true) { width = $1 } })
        .background(WindowReader(shell: shell))
        .overlay { if let zone = shell.dropZone { DropChoice(name: fileURL?.lastPathComponent, zone: zone) } }
        .onDrop(of: [.fileURL], delegate: FileDrop(fileURL: fileURL, shell: shell, width: width))
        .onChange(of: fileURL, initial: true) { shell.fileURL = $1 }
        .overlay(alignment: .top) {
            if shell.quickOpenVisible, let root = browser.root(for: fileURL) {
                QuickOpen(store: FolderStore.store(for: root), shell: shell) { shell.quickOpenVisible = false }
                    .padding(.top, 40)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { browser.sidebarVisible.toggle() } label: { Image(systemName: "folder") }
                    .buttonStyle(ToolButtonStyle(active: browser.sidebarVisible, size: 15))
                    .accessibilityLabel("文件夹侧栏")
                    .hint(browser.sidebarVisible ? "收起文件夹侧栏（⌃⌘S）" : "显示文件夹侧栏（⌃⌘S）")
            }
        }
    }

    @ViewBuilder private var sidebar: some View {
        Group {
            if let root = browser.root(for: fileURL) {
                FolderSidebar(store: FolderStore.store(for: root), browser: browser, shell: shell, fileURL: fileURL)
                    .id(root)
            } else {
                VStack(spacing: 10) {
                    Text("保存文稿后显示所在的文件夹").font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("打开文件夹…") { browser.chooseFolder(beside: shell.window) }
                }.padding(16).frame(maxHeight: .infinity)
            }
        }
        .frame(width: sidebarWidth)
        .background(Color(nsColor: .markpeakEditorBackground))
        SidebarDivider(width: $sidebarWidth)
    }
}

/// 把文件拖进窗口：左半边打开，右半边与当前文件对比
struct FileDrop: DropDelegate {
    enum Zone { case open, compare }
    let fileURL: URL?
    let shell: ShellState
    let width: CGFloat

    static func zone(x: CGFloat, width: CGFloat, canCompare: Bool) -> Zone { canCompare && x > width / 2 ? .compare : .open }

    @MainActor static func finish(_ urls: [URL], zone: Zone, in shell: ShellState) {
        shell.dropZone = nil
        if zone == .compare, let current = shell.fileURL, let first = urls.first { CompareWindows.open(current, first, beside: shell.window) } else {
            urls.prefix(20).forEach { Workspace.open($0, beside: shell.window) }
        }
    }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }
    func dropExited(info: DropInfo) { shell.dropZone = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let next = Self.zone(x: info.location.x, width: width, canCompare: fileURL != nil)
        if shell.dropZone != next { shell.dropZone = next }
        return DropProposal(operation: .copy)
    }
    func performDrop(info: DropInfo) -> Bool {
        let zone = Self.zone(x: info.location.x, width: width, canCompare: fileURL != nil), shell = shell
        let providers = info.itemProviders(for: [.fileURL])
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await withCheckedContinuation({ next in _ = provider.loadObject(ofClass: URL.self) { url, _ in next.resume(returning: url) } }) { urls.append(url) }
            }
            Self.finish(urls, zone: zone, in: shell)
        }
        return true
    }
}

/// 网页视图会先接住拖放，外层收不到。拖的是文件时由这里交给窗口处理；
/// Markdown 编辑时拖进来的图片仍归网页，插入正文
final class DropAwareWebView: WKWebView {
    private var shell: ShellState? { ShellState.of(window) }
    /// 这些文件由网页自己处理
    var keeps: (([URL]) -> Bool)?

    private func files(_ info: NSDraggingInfo) -> [URL]? {
        guard shell != nil, info.draggingSource == nil, let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty, keeps?(urls) != true else { return nil }
        return urls
    }
    private func zone(_ info: NSDraggingInfo) -> FileDrop.Zone {
        let host = window?.contentView
        return FileDrop.zone(x: host?.convert(info.draggingLocation, from: nil).x ?? 0, width: host?.bounds.width ?? 1, canCompare: shell?.fileURL != nil)
    }

    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation {
        guard files(info) != nil else { return super.draggingEntered(info) }
        shell?.dropZone = zone(info)
        return .copy
    }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        guard files(info) != nil else { return super.draggingUpdated(info) }
        let next = zone(info)
        if shell?.dropZone != next { shell?.dropZone = next }
        return .copy
    }
    override func draggingExited(_ info: NSDraggingInfo?) {
        shell?.dropZone = nil
        super.draggingExited(info)
    }
    override func prepareForDragOperation(_ info: NSDraggingInfo) -> Bool { files(info) != nil || super.prepareForDragOperation(info) }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        guard let urls = files(info), let shell else { return super.performDragOperation(info) }
        FileDrop.finish(urls, zone: zone(info), in: shell)
        return true
    }
}

private struct DropChoice: View {
    let name: String?
    let zone: FileDrop.Zone
    var body: some View {
        HStack(spacing: 14) {
            tile("在新标签页打开", "plus.rectangle.on.rectangle", zone == .open)
            if let name { tile("与「\(name)」对比", "rectangle.split.2x1", zone == .compare) }
        }
        .padding(24)
        .background(.regularMaterial)
        .allowsHitTesting(false)
    }
    private func tile(_ title: String, _ symbol: String, _ active: Bool) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 34, weight: .light))
            Text(title).font(.system(size: 14, weight: .medium)).lineLimit(2).multilineTextAlignment(.center)
        }
        .foregroundStyle(active ? Color.accentColor : Color.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 14).strokeBorder(active ? Color.accentColor : Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: active ? 2 : 1, dash: [7])))
    }
}

/// 新打开的文件作为标签页落在最近用过的窗口里
@MainActor
enum DocumentTabs {
    private static weak var last: NSWindow?
    /// 合并过的窗口。内容重建时会再走到这里，用户拖出去的窗口不能又被并回来
    private static let adopted = NSHashTable<NSWindow>.weakObjects()
    private static var observer: NSObjectProtocol?

    static func adopt(_ window: NSWindow) {
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { note in
                MainActor.assumeIsolated { if let window = note.object as? NSWindow, window.tabbingIdentifier == "AnyPeakDocument" { last = window } }
            }
        }
        guard !adopted.contains(window) else { return }
        adopted.add(window)
        defer { last = window }
        guard NSWindow.userTabbingPreference != .manual, (window.tabGroup?.windows.count ?? 1) == 1, let host = host(for: window) else { return }
        host.addTabbedWindow(window, ordered: .above)
    }

    static func host(for window: NSWindow) -> NSWindow? {
        let open = NSDocumentController.shared.documents.flatMap { $0.windowControllers.compactMap(\.window) }
        func fits(_ other: NSWindow) -> Bool { other !== window && other.isVisible && !other.isMiniaturized && other.tabbingIdentifier == "AnyPeakDocument" && open.contains(other) }
        return last.flatMap { fits($0) ? $0 : nil } ?? open.last(where: fits)
    }
}

/// 记下所在窗口，并让后来打开的文件落在同一窗口的标签页里
private struct WindowReader: NSViewRepresentable {
    let shell: ShellState
    func makeNSView(context: Context) -> NSView { Reader(shell) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Reader: NSView {
        weak var shell: ShellState?
        init(_ shell: ShellState) { self.shell = shell; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            shell?.window = window
            shell?.isOuter = true
            UnsavedChanges.attached(to: window)
            window.tabbingIdentifier = "AnyPeakDocument"
            window.tabbingMode = .preferred
            // 系统只在有主窗口时自动合并。从访达打开、应用不在前台时由这里合并，每个窗口只处理一次
            DispatchQueue.main.async { [weak window] in window.map(DocumentTabs.adopt) }
        }
    }
}

private struct SidebarDivider: View {
    @ObservedObject private var settings = ReadingSettings.shared // 换主题后重新取色
    @Binding var width: Double
    @State private var start: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .markpeakDivider))
            .frame(width: 1)
            .padding(.horizontal, 2)
            .background(Color(nsColor: .markpeakEditorBackground))
            .contentShape(Rectangle())
            .cursor(.resizeLeftRight, held: start != nil)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    if start == nil { start = width }
                    width = min(420, max(170, (start ?? width) + value.translation.width))
                }
                .onEnded { _ in start = nil })
            .help("拖动调整侧栏宽度")
    }
}

struct ToastView: View {
    @ObservedObject var notice: ToastState
    var body: some View {
        if let toast = notice.message {
            Text(toast)
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                .padding(.bottom, 22)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
