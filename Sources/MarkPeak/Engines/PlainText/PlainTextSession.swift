import AppKit
import SwiftUI

/// 纯文本、代码和配置文件：原生文本视图编辑，保存时保持原来的编码和换行符
@MainActor
final class PlainTextSession: ViewerSession {
    let kind = FileKind.plainText
    let shell = ShellState()
    let capabilities: ViewerCapabilities = [.editable, .searchable, .zoomable, .printable]
    @Published var fileURL: URL?
    @Published private(set) var zoom: CGFloat = 1
    @Published var wraps = UserDefaults.standard.object(forKey: "plainTextWraps") as? Bool ?? true { didSet { UserDefaults.standard.set(wraps, forKey: "plainTextWraps") } }
    @Published private(set) var line = 1
    @Published private(set) var column = 1
    @Published private(set) var problem: JSONText.Problem?
    let search = TextFindState()
    weak var textView: PlainTextEditor?

    private let untitledExtension: String?
    private var ext: String { (fileURL?.pathExtension ?? untitledExtension ?? "").lowercased() }
    var language: String? { SyntaxHighlighter.language(for: fileURL ?? untitledExtension.map { URL(fileURLWithPath: "/未命名.\($0)") }) }
    var isJSON: Bool { language == "json" && !["json5", "jsonc"].contains(ext) }

    init(url: URL?, untitledExtension: String? = nil) {
        fileURL = url
        self.untitledExtension = untitledExtension
    }

    // MARK: 缩放和打印

    func zoomIn() { zoom = min(3, zoom + 0.1) }
    func zoomOut() { zoom = max(0.6, zoom - 0.1) }
    func zoomReset() { zoom = 1 }

    func printDocument() {
        guard let textView, let window = textView.window else { return }
        printOperation(textView.string).runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    /// 打印用单独的浅色视图，长行折行
    func printOperation(_ text: String) -> NSPrintOperation {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.isVerticallyCentered = false
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: info.imageablePageBounds.width, height: 10))
        view.appearance = NSAppearance(named: .aqua)
        view.string = text
        view.font = .monospacedSystemFont(ofSize: 9.5, weight: .regular)
        view.sizeToFit()
        let operation = NSPrintOperation(view: view, printInfo: info)
        operation.jobTitle = fileURL?.lastPathComponent ?? "文本"
        return operation
    }

    // MARK: 光标与校验

    func moved(to location: Int, in text: NSString) {
        let end = min(location, text.length)
        let (newLine, start) = Self.line(at: end, in: text)
        if line != newLine { line = newLine }
        let newColumn = end - start + 1
        if column != newColumn { column = newColumn }
    }

    /// 光标所在的行号，和最近一个换行符之后的位置。行尾的写法与系统按行遍历时相同，\r\n 算一个
    nonisolated static func line(at end: Int, in text: NSString) -> (line: Int, start: Int) {
        var breaks = 0, start = 0, last: unichar = 0
        text.eachBlock(upTo: end) { offset, block in
            for (index, unit) in block.enumerated() {
                switch unit {
                case 10:
                    if last != 13 { breaks += 1 }
                    start = offset + index + 1
                case 13, 0x85, 0x2028, 0x2029: breaks += 1
                default: break
                }
                last = unit
            }
        }
        // 光标紧跟在 \n 以外的行尾后面时，还算在这一行
        return ([13, 0x85, 0x2028, 0x2029].contains(last) ? breaks : breaks + 1, start)
    }

    func validate(_ text: String) {
        let found = isJSON && !text.isEmpty && text.utf8.count < 2_000_000 ? JSONText.check(text) : nil
        if problem != found { problem = found }
    }

    func go(toLine target: Int) {
        guard let textView else { return }
        let text = textView.string as NSString
        var current = 1, location = 0
        while current < target, location < text.length {
            location = NSMaxRange(text.lineRange(for: NSRange(location: location, length: 0)))
            current += 1
        }
        let range = text.lineRange(for: NSRange(location: min(location, text.length), length: 0))
        textView.setSelectedRange(range)
        textView.scrollRangeToVisible(range)
        textView.window?.makeFirstResponder(textView)
    }

    func reveal(_ target: OpenTarget, query: String) {
        if case .line(let line) = target { go(toLine: line + 1) }
    }

    func rewriteJSON(_ change: (String) throws -> String) {
        guard let textView else { return }
        do {
            let text = try change(textView.string)
            guard text != textView.string else { flash("已经是这种格式"); return }
            textView.replaceAll(with: text)
        } catch let error as JSONText.Problem {
            flash("第 \(error.line) 行：\(error.message)")
            go(toLine: error.line)
        } catch { flash(error.localizedDescription) }
    }

    // MARK: 查找与替换

    func showFind() {
        search.visible = true
        search.focus += 1
        if let textView, textView.selectedRange().length > 0, textView.selectedRange().length < 200 {
            let selected = (textView.string as NSString).substring(with: textView.selectedRange())
            if !selected.contains("\n") { search.query = selected }
        }
        find(from: textView?.selectedRange().location ?? 0)
    }
    func hideFind() {
        search.visible = false
        textView?.showMatches([], current: nil)
        textView.map { _ = $0.window?.makeFirstResponder($0) }
    }
    func findNext() { step(1) }
    func findPrevious() { step(-1) }

    private var matchesCurrentDocument = false
    func invalidateFind() { matchesCurrentDocument = false }

    /// 文字或选项变化后重新查找
    func find(from location: Int = 0) {
        guard search.visible, let textView else { return }
        matchesCurrentDocument = true
        guard let found = TextSearch.matches(search.query, in: textView.string, matchCase: search.matchCase, regex: search.regex) else {
            search.set([], invalid: true)
            textView.showMatches([], current: nil)
            return
        }
        search.set(found, invalid: false)
        search.index = found.isEmpty ? 0 : (found.firstIndex { $0.location >= location } ?? 0) + 1
        reveal()
    }

    private func step(_ delta: Int) {
        guard search.visible else { showFind(); return }
        guard matchesCurrentDocument else { find(); return }
        guard !search.ranges.isEmpty else { return }
        search.index = (search.index - 1 + delta + search.ranges.count) % search.ranges.count + 1
        reveal()
    }

    private func reveal() {
        let current = search.ranges.indices.contains(search.index - 1) ? search.ranges[search.index - 1] : nil
        textView?.showMatches(search.ranges, current: current)
        if let current { textView?.scrollRangeToVisible(current) }
    }

    func replace(all: Bool) {
        guard let textView, !search.query.isEmpty else { return }
        if all {
            guard let result = TextSearch.replaceAll(search.query, with: search.replacement, in: textView.string, matchCase: search.matchCase, regex: search.regex) else { return }
            if result.count > 0 { textView.replaceAll(with: result.text) }
            flash("替换了 \(result.count) 处")
            find()
            return
        }
        if !matchesCurrentDocument { find(); return }
        guard search.ranges.indices.contains(search.index - 1) else { return }
        let range = search.ranges[search.index - 1]
        guard NSMaxRange(range) <= (textView.string as NSString).length else { find(); return }
        let text = TextSearch.replacement(search.replacement, query: search.query, for: range, in: textView.string, matchCase: search.matchCase, regex: search.regex)
        textView.insertText(text, replacementRange: range)
        find(from: range.location + (text as NSString).length)
    }
}

extension NSString {
    /// 分块取出字符，比逐行查找快得多
    func eachBlock(upTo end: Int, _ use: (Int, UnsafeBufferPointer<unichar>) -> Void) {
        withUnsafeTemporaryAllocation(of: unichar.self, capacity: 16_384) { buffer in
            var at = 0
            while at < end {
                let count = min(buffer.count, end - at)
                getCharacters(buffer.baseAddress!, range: NSRange(location: at, length: count))
                use(at, UnsafeBufferPointer(rebasing: buffer[..<count]))
                at += count
            }
        }
    }
}

@MainActor
final class TextFindState: ObservableObject {
    @Published var visible = false
    @Published var query = ""
    @Published var replacement = ""
    @Published var matchCase = false
    @Published var regex = false
    @Published var focus = 0
    @Published var index = 0
    @Published private(set) var ranges: [NSRange] = []
    @Published private(set) var invalid = false

    func set(_ ranges: [NSRange], invalid: Bool) { (self.ranges, self.invalid) = (ranges, invalid) }

    var status: String {
        if query.isEmpty { return "" }
        if invalid { return "表达式有误" }
        if ranges.isEmpty { return "无结果" }
        return "\(index)/\(ranges.count >= TextSearch.limit ? "5,000+" : "\(ranges.count)")"
    }
}
