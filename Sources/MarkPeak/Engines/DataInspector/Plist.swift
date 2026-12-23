import AppKit
import SwiftUI

/// 属性列表的一项。整棵树在后台一次建好
final class PlistNode: DataNode {
    private let name: String, kind: String, text: String, location: String, items: [PlistNode], raw: Any
    override var key: String { name }
    override var type: String { kind }
    override var value: String { text }
    override var path: String { location }
    override var children: [DataNode] { items }
    override var isContainer: Bool { !items.isEmpty }
    override var copied: String {
        switch raw {
        case let string as String: return string
        case let data as Data: return data.base64EncodedString()
        case is [String: Any], is [Any]: return Self.xml(raw) ?? text
        default: return text
        }
    }

    init(_ raw: Any, key: String = "根", path: String = "") {
        (name, self.raw, location) = (key, raw, path)
        func join(_ part: String) -> String { path.isEmpty ? part : path + "." + part } // 与 plutil -extract 的写法一致
        switch raw {
        case let table as [String: Any]:
            items = table.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { PlistNode(table[$0]!, key: $0, path: join($0.replacingOccurrences(of: ".", with: "\\."))) }
            (kind, text) = ("字典", "\(items.count) 项")
        case let list as [Any]:
            items = list.enumerated().map { PlistNode($1, key: "\($0)", path: join("\($0)")) }
            (kind, text) = ("数组", "\(items.count) 项")
        default:
            items = []
            (kind, text) = Self.describe(raw)
        }
    }

    private static func describe(_ raw: Any) -> (String, String) {
        switch raw {
        case let string as String: return ("字符串", string)
        case let data as Data: return ("数据", Int64(data.count).formatted(.byteCount(style: .file)) + (data.isEmpty ? "" : "  " + data.prefix(24).map { String(format: "%02x", $0) }.joined() + (data.count > 24 ? "…" : "")))
        case let date as Date: return ("日期", date.formatted(date: .numeric, time: .standard))
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return ("布尔", number.boolValue ? "true" : "false") }
            return (CFNumberIsFloatType(number) ? "小数" : "整数", number.stringValue)
        default:
            // 归档对象里的引用编号，系统没有公开这个类型
            let text = "\(raw)"
            return ("引用", text.range(of: "value = ").map { String(text[$0.upperBound...].prefix { $0.isNumber }) } ?? text)
        }
    }

    static func xml(_ raw: Any) -> String? { (try? PropertyListSerialization.data(fromPropertyList: raw, format: .xml, options: 0)).map { String(decoding: $0, as: UTF8.self) } }

    func search(_ query: String, limit: Int = 5_000) -> [PlistNode] {
        var found: [PlistNode] = []
        func walk(_ node: PlistNode) {
            for item in node.items where found.count < limit && !Task.isCancelled {
                if item.name.range(of: query, options: .caseInsensitive) != nil || item.items.isEmpty && item.text.range(of: query, options: .caseInsensitive) != nil { found.append(item) }
                walk(item)
            }
        }
        walk(self)
        return found
    }
}

@MainActor
final class PlistSession: ViewerSession {
    enum Mode: String, CaseIterable { case tree = "键值", xml = "XML" }
    struct Content: @unchecked Sendable { let root: PlistNode; let xml: String; let binary: Bool }

    let kind = FileKind.structuredData
    let shell = ShellState()
    let fileURL: URL?
    let url: URL
    var capabilities: ViewerCapabilities { mode == .xml ? [.searchable, .zoomable] : [.searchable] }
    @Published var mode = Mode.tree
    @Published private(set) var content: Content?
    @Published private(set) var failure: String?
    @Published var query = "" { didSet { if query != oldValue { search() } } }
    @Published private(set) var results: [PlistNode]?
    @Published private(set) var version = 0
    @Published var selected: DataNode?
    @Published private(set) var focus = 0
    let source: PlainTextSession
    private var searching: Task<Void, Never>?

    init(url: URL) {
        (fileURL, self.url, source) = (url, url, PlainTextSession(url: URL(fileURLWithPath: "/" + url.deletingPathExtension().lastPathComponent + ".plist")))
        Task { [weak self] in
            do {
                let content = try await Task.detached(priority: .userInitiated) { try Self.read(url) }.value
                self?.content = content
                self?.version += 1
            } catch { self?.failure = "属性列表已损坏，无法读取。" }
        }
    }

    nonisolated static func read(_ url: URL) throws -> Content {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var format = PropertyListSerialization.PropertyListFormat.xml
        let raw = try PropertyListSerialization.propertyList(from: data, format: &format)
        // 本来就是 XML 的显示原文，保留注释和键的顺序
        let original = format == .xml ? try? EditableTextDocument(data: data).text : nil
        return Content(root: PlistNode(raw), xml: original ?? PlistNode.xml(raw) ?? "", binary: format == .binary)
    }

    func showFind() { if mode == .xml { source.showFind() } else { focus += 1 } }
    func findNext() { if mode == .xml { source.findNext() } }
    func findPrevious() { if mode == .xml { source.findPrevious() } }
    func zoomIn() { source.zoomIn() }
    func zoomOut() { source.zoomOut() }
    func zoomReset() { source.zoomReset() }

    private func search() {
        searching?.cancel()
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let content else { results = nil; version += 1; return }
        searching = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let work = Task.detached { SearchResult(nodes: content.root.search(text)) }
            let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            (self.results, self.selected) = (found.nodes, nil)
            self.version += 1
        }
    }
    private struct SearchResult: @unchecked Sendable { let nodes: [PlistNode] }

    func exportXML() {
        guard let content, let window = shell.window ?? NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + (content.binary ? "（XML）.plist" : ".xml")
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK, let target = panel.url, let self else { return }
            do { try self.writeXML(to: target); self.shell.flash("已导出「\(target.lastPathComponent)」") } catch { self.shell.present(error) }
        }
    }
    func writeXML(to target: URL) throws { try Data((content?.xml ?? "").utf8).write(to: target, options: .atomic) }
}

struct PlistViewer: View {
    let url: URL
    @StateObject private var session: PlistSession

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: PlistSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            if let failure = session.failure { ExternalOnly(url: url, reason: failure) } else if let content = session.content {
                VStack(spacing: 0) {
                    ViewerBar {
                        Picker("显示", selection: $session.mode) { ForEach(PlistSession.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                            .pickerStyle(.segmented).labelsHidden().fixedSize().hint("按键值查看或查看 XML 源码")
                        if session.mode == .tree {
                            BarSearch(prompt: "搜索键或值", text: $session.query, focus: session.focus).padding(.leading, 10)
                            ViewerSeparator()
                            Button("复制键路径") { session.selected.map { DataClipboard.copy($0.path); session.flash("已复制键路径") } }.controlSize(.small).disabled(session.selected == nil).hint("可直接用于 plutil -extract")
                            Button("复制值") { session.selected.map { DataClipboard.copy($0.copied); session.flash("已复制值") } }.controlSize(.small).disabled(session.selected == nil).hint("字典和数组复制为 XML（⌘C）").padding(.leading, 6)
                        }
                        ViewerSeparator()
                        Button("导出 XML…") { session.exportXML() }.controlSize(.small).hint("另存为 XML 格式的属性列表")
                        Text(status(content)).font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 10)
                    }
                    if session.mode == .tree {
                        let results = session.results
                        DataOutline(count: results?.count ?? 1, version: session.version, showsPath: results != nil, expandsFirst: results == nil,
                                    node: { results?[$0] ?? content.root }, select: { session.selected = $0 })
                    } else {
                        PlainTextCanvas(text: .constant(content.xml), session: session.source, editable: false)
                            .overlay(alignment: .topTrailing) { TextFindBar(session: session.source, search: session.source.search, editable: false) }
                    }
                }
                .background(Color(nsColor: .markpeakPaper))
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
    }

    private func status(_ content: PlistSession.Content) -> String {
        if session.mode == .tree, let results = session.results { return results.isEmpty ? "没有找到" : "找到 \(results.count.formatted()) 项" }
        return content.binary ? "二进制格式 · 只读" : "XML 格式 · 只读"
    }
}
