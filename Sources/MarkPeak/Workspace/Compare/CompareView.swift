import AppKit
import MarkPeakStyle
import SwiftUI

/// 两个文件并排对比：文本、代码、合同和 PDF 比文字，照片同步缩放
@MainActor
enum CompareWindows {
    private static var windows: [NSWindow] = []
    static var isOpen: Bool { !windows.isEmpty }

    @discardableResult
    static func open(_ left: URL, _ right: URL, beside parent: NSWindow? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "\(left.lastPathComponent) ↔ \(right.lastPathComponent)"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 320)
        window.contentViewController = NSHostingController(rootView: CompareView(left: left, right: right))
        window.setContentSize(NSSize(width: 1160, height: 760))
        if let parent { window.setFrameTopLeftPoint(NSPoint(x: parent.frame.minX + 30, y: parent.frame.maxY - 30)) } else { window.center() }
        windows.append(window)
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { note in
            MainActor.assumeIsolated {
                windows.removeAll { $0 === note.object as? NSWindow }
                token.map(NotificationCenter.default.removeObserver)
                token = nil
            }
        }
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// 选一个文件和当前文件对比
    static func choose(against url: URL, beside window: NSWindow?) {
        let panel = NSOpenPanel()
        panel.message = "选择要和「\(url.lastPathComponent)」对比的文件"
        panel.prompt = "对比"
        panel.directoryURL = url.deletingLastPathComponent()
        let done: (NSApplication.ModalResponse) -> Void = { if $0 == .OK, let other = panel.url { open(url, other, beside: window) } }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}

enum CompareSource {
    struct TooLarge: Error {}
    /// 两边都要整个读进来逐行比，再大会占满内存
    static let sizeLimit = 50 * 1024 * 1024

    /// 取出能对比的文字。JSON 先统一排版，只剩内容上的差别
    static func text(_ url: URL, normalizesJSON: Bool = true) throws -> String? {
        let kind = FileKindRouter.kind(of: url)
        switch kind {
        case .pdf, .word, .quickLook:
            guard SearchableText.canSearch(kind, url) else { return nil }
            return SearchableText.parts(url, kind: kind).map(\.text).joined(separator: "\n")
        case .markdown, .plainText, .spreadsheet, .webDocument, .structuredData:
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > sizeLimit { throw TooLarge() }
            if url.pathExtension.lowercased() == "plist" {
                let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
                return String(decoding: try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0), as: UTF8.self)
            }
            guard let text = try? EditableTextDocument(data: Data(contentsOf: url)).text else { return nil }
            return normalizesJSON && url.pathExtension.lowercased() == "json" ? (try? JSONText.format(text)) ?? text : text
        default: return nil
        }
    }
}

struct CompareView: View {
    @State var left: URL
    @State var right: URL
    @State private var rows: [TextDiff.Row]?
    @State private var failure: String?
    @State private var onlyChanges = false
    @State private var normalizesJSON = true
    @State private var current = 0
    /// 只有一处差别时序号不变，靠它再次滚回去
    @State private var jumps = 0
    @ObservedObject private var settings = ReadingSettings.shared // 换主题后重新取色

    private var images: Bool { FileKindRouter.kind(of: left) == .image && FileKindRouter.kind(of: right) == .image }
    private var json: Bool { left.pathExtension.lowercased() == "json" && right.pathExtension.lowercased() == "json" }

    var body: some View {
        VStack(spacing: 0) {
            bar
            HStack(spacing: 0) {
                name(left); Divider(); name(right)
            }.frame(height: 26)
            Divider()
            if images { ImageCompareView(left: left, right: right).id([left, right]) } else if let failure {
                ContentUnavailableView(failure, systemImage: "doc.on.doc")
            } else if let rows { DiffTable(rows: onlyChanges ? Self.focused(rows) : rows, target: Self.starts(rows).indices.contains(current) ? Self.starts(rows)[current] : nil, jumps: jumps, theme: settings.style.theme) } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .markpeakPaper))
        .task(id: [left.path, right.path, "\(normalizesJSON)"]) { await load() }
    }

    private var bar: some View {
        ViewerBar {
            ViewerTool("arrow.left.arrow.right", "交换左右") { swap(&left, &right) }
            if !images, let rows {
                let starts = Self.starts(rows)
                ViewerTool("line.3.horizontal.decrease", onlyChanges ? "显示全部内容" : "只看有差别的部分", active: onlyChanges) { onlyChanges.toggle() }
                if json { ViewerTool("curlybraces", normalizesJSON ? "按原文对比" : "统一排版后对比", active: normalizesJSON) { normalizesJSON.toggle() } }
                ViewerSeparator()
                ViewerTool("chevron.up", "上一处差别", disabled: starts.isEmpty) { current = (current - 1 + starts.count) % starts.count; jumps += 1 }
                ViewerTool("chevron.down", "下一处差别", disabled: starts.isEmpty) { current = (current + 1) % starts.count; jumps += 1 }
                Text(starts.isEmpty ? "内容相同" : "\(starts.count) 处差别").font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 8)
            }
        }
    }

    private func name(_ url: URL) -> some View {
        Text(url.lastPathComponent).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity).padding(.horizontal, 10).help(url.path)
    }

    private func load() async {
        guard !images else { return }
        let (left, right, normalizes) = (left, right, normalizesJSON)
        let result = await Task.detached(priority: .userInitiated) { () -> Result<[TextDiff.Row], Error> in
            Result {
                guard let a = try CompareSource.text(left, normalizesJSON: normalizes), let b = try CompareSource.text(right, normalizesJSON: normalizes) else { throw CocoaError(.featureUnsupported) }
                return TextDiff.rows(a, b)
            }
        }.value
        guard !Task.isCancelled else { return }
        current = 0
        switch result {
        case .success(let value): (rows, failure) = (value, nil)
        case .failure(let error): failure = error is CompareSource.TooLarge ? "文件超过 50 MB，太大了不能对比" : "这两个文件不能对比。支持文本、代码、PDF、Word、PPT 和图片"
        }
    }

    /// 每一段连续改动的起点
    static func starts(_ rows: [TextDiff.Row]) -> [Int] {
        rows.indices.filter { rows[$0].changed && ($0 == 0 || !rows[$0 - 1].changed) }.map { rows[$0].id }
    }

    /// 改动及前后各三行
    static func focused(_ rows: [TextDiff.Row], context: Int = 3) -> [TextDiff.Row] {
        var keep = IndexSet()
        for index in rows.indices where rows[index].changed { keep.insert(integersIn: max(0, index - context)...min(rows.count - 1, index + context)) }
        return keep.map { rows[$0] }
    }
}

/// 几万行也只创建看得见的行
struct DiffTable: NSViewRepresentable {
    let rows: [TextDiff.Row]
    let target: Int?
    var jumps = 0
    var theme = ReadingTheme.paper

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.headerView = nil
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.backgroundColor = .markpeakPaper
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.resized), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.rows != rows { coordinator.rows = rows; coordinator.table?.reloadData() }
        if coordinator.theme != theme {
            coordinator.theme = theme
            coordinator.table?.backgroundColor = .markpeakPaper
            coordinator.table?.reloadData()
        }
        guard let target, coordinator.target != target || coordinator.jumps != jumps, let index = rows.firstIndex(where: { $0.id == target }), let table = coordinator.table else { return }
        if coordinator.target != nil || index > 0 {
            // 刚打开时还没有宽度，行高不准，等排好再定位
            let last = rows.count - 1
            DispatchQueue.main.async { [weak table] in
                table?.scrollRowToVisible(min(last, index + 8))
                table?.scrollRowToVisible(max(0, index - 3))
            }
        }
        coordinator.target = target
        coordinator.jumps = jumps
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var rows: [TextDiff.Row] = []
        var target: Int?
        var jumps = 0
        var theme = ReadingTheme.paper
        weak var table: NSTableView?
        private var width: CGFloat = 0

        @objc func resized() {
            guard let table, abs(table.bounds.width - width) > 1 else { return }
            width = table.bounds.width
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<table.numberOfRows))
        }
        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
        func tableView(_ table: NSTableView, heightOfRow row: Int) -> CGFloat { DiffCell.height(rows[row], width: table.bounds.width) }
        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let cell = table.makeView(withIdentifier: .init("diff"), owner: nil) as? DiffCell ?? DiffCell()
            cell.identifier = .init("diff")
            cell.row = rows[row]
            return cell
        }
    }
}

private final class DiffCell: NSView {
    var row: TextDiff.Row? { didSet { needsDisplay = true; setAccessibilityLabel([row?.left?.text, row?.right?.text].compactMap { $0 }.joined(separator: " | ")) } }
    private static let gutter: CGFloat = 46
    private static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    override var isFlipped: Bool { true }

    private static func text(_ side: TextDiff.Side, _ tint: NSColor?) -> NSAttributedString {
        let result = NSMutableAttributedString(string: side.text.isEmpty ? " " : side.text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        if let tint { for range in side.changes where range.upperBound <= result.length { result.addAttribute(.backgroundColor, value: tint.withAlphaComponent(0.38), range: NSRange(range)) } }
        return result
    }
    private static func size(_ side: TextDiff.Side?, _ width: CGFloat) -> CGFloat {
        guard let side else { return 0 }
        return ceil(text(side, nil).boundingRect(with: NSSize(width: max(40, width - gutter - 10), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin]).height)
    }
    static func height(_ row: TextDiff.Row, width: CGFloat) -> CGFloat { max(16, size(row.left, width / 2), size(row.right, width / 2)) + 3 }

    override func draw(_ dirty: NSRect) {
        guard let row else { return }
        let half = (bounds.width / 2).rounded()
        for (side, x, tint) in [(row.left, CGFloat(0), NSColor.systemRed), (row.right, half, NSColor.systemGreen)] {
            let area = NSRect(x: x, y: 0, width: half, height: bounds.height)
            if row.changed { (side == nil ? NSColor.labelColor.withAlphaComponent(0.04) : tint.withAlphaComponent(0.13)).setFill(); area.fill() }
            guard let side else { continue }
            let number = NSAttributedString(string: "\(side.number)", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor])
            number.draw(at: NSPoint(x: x + Self.gutter - 10 - number.size().width, y: 2.5))
            Self.text(side, row.changed ? tint : nil).draw(with: NSRect(x: x + Self.gutter, y: 1.5, width: half - Self.gutter - 10, height: bounds.height), options: [.usesLineFragmentOrigin])
        }
        NSColor.separatorColor.setFill()
        NSRect(x: half - 0.5, y: 0, width: 1, height: bounds.height).fill()
    }
}
