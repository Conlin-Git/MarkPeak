import AppKit
import SwiftUI

/// 大日志：映射到内存，只解码看得见的行，几百 MB 也能立即打开。只读
@MainActor
final class LargeTextSession: ViewerSession {
    let kind = FileKind.plainText
    let fileURL: URL?
    let shell = ShellState()
    let capabilities: ViewerCapabilities = [.searchable, .zoomable]
    @Published private(set) var index: LineIndex?
    @Published private(set) var zoom: CGFloat = 1
    @Published var findVisible = false
    @Published var query = ""
    @Published private(set) var hits: [Int] = []
    @Published private(set) var current = 0
    @Published private(set) var searching = false
    weak var table: NSTableView?
    private var work: Task<Void, Never>?

    init(url: URL) {
        fileURL = url
        Task { [weak self] in
            let index = await Task.detached(priority: .userInitiated) { LineIndex(url) }.value
            self?.index = index
            if let self, !self.query.isEmpty { self.search() }
        }
    }

    func zoomIn() { zoom = min(2.5, zoom + 0.1) }
    func zoomOut() { zoom = max(0.7, zoom - 0.1) }
    func zoomReset() { zoom = 1 }
    func showFind() { findVisible = true }
    func reveal(_ target: OpenTarget, query: String) {
        findVisible = true
        self.query = query
    }
    func findNext() { step(1) }
    func findPrevious() { step(-1) }

    func search() {
        work?.cancel()
        hits = []
        guard let index, !query.isEmpty else { searching = false; return }
        searching = true
        work = Task { [query, weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let scan = Task.detached(priority: .userInitiated) { index.lines(containing: query) }
            let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, let self else { return }
            (self.hits, self.current, self.searching) = (found, 0, false)
            self.reveal()
        }
    }

    private func step(_ delta: Int) {
        guard findVisible, !hits.isEmpty else { showFind(); return }
        current = (current + delta + hits.count) % hits.count
        reveal()
    }

    private func reveal() {
        guard hits.indices.contains(current), let table else { return }
        table.selectRowIndexes([hits[current]], byExtendingSelection: false)
        table.scrollRowToVisible(min(table.numberOfRows - 1, hits[current] + 6))
        table.scrollRowToVisible(hits[current])
    }
}

/// 每行的起点。行内容在用到时才解码
final class LineIndex: @unchecked Sendable {
    private let data: Data
    let readFailed: Bool
    private let starts: [UInt64]
    private let encoding: String.Encoding
    var count: Int { starts.count }

    init(_ url: URL) {
        // 本机磁盘上映射是安全的，日志被截断或轮转后仍读到打开时的内容。移动硬盘和网络盘断开时，读映射的内容会让应用崩溃，
        // mappedIfSafe 遇到这类磁盘会读进内存。特别大的读不起，仍用映射
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let contents = try? Data(contentsOf: url, options: size > 1 << 30 ? .alwaysMapped : .mappedIfSafe)
        readFailed = contents == nil
        let data = contents ?? Data()
        // 先匹配较长的 BOM。UTF-16/32 中的 0x0A 也可能只是一个字的一部分。
        let markers: [([UInt8], String.Encoding, Int)] = [
            ([0xff, 0xfe, 0, 0], .utf32LittleEndian, 4), ([0, 0, 0xfe, 0xff], .utf32BigEndian, 4),
            ([0xff, 0xfe], .utf16LittleEndian, 2), ([0xfe, 0xff], .utf16BigEndian, 2),
            ([0xef, 0xbb, 0xbf], .utf8, 1)
        ]
        let marker = markers.first { data.starts(with: $0.0) }
        let width = marker?.2 ?? 1
        var starts: [UInt64] = [UInt64(marker?.0.count ?? 0)]
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            let newline = Array("\n".data(using: marker?.1 ?? .utf8) ?? Data([10]))
            let offset = newline.firstIndex(of: 10) ?? 0
            var carriage = newline
            carriage[offset] = 13
            func next(_ marker: [UInt8], from start: Int) -> Int {
                var at = start
                while at < raw.count, let found = memchr(base + at, Int32(marker[offset]), raw.count - at) {
                    let position = base.distance(to: UnsafeRawPointer(found))
                    if width == 1 { return position }
                    let start = position - offset
                    if start >= 0, start % width == 0, start + width <= raw.count,
                       raw[start..<(start + width)].elementsEqual(marker) { return start }
                    at = position + 1
                }
                return raw.count
            }
            // 分别向前扫描一次，避免每遇到一个 LF 都重新在剩余全文中找 CR。
            var cr = next(carriage, from: Int(starts[0])), lf = next(newline, from: Int(starts[0]))
            while min(cr, lf) < raw.count {
                let end = cr < lf && cr + width == lf ? lf + width : min(cr, lf) + width
                guard end < raw.count else { break }
                starts.append(UInt64(end))
                if cr < end { cr = next(carriage, from: end) }
                if lf < end { lf = next(newline, from: end) }
            }
        }
        self.data = data
        self.starts = starts
        if let marker { encoding = marker.1 }
        else {
            // 很长的纯 ASCII 前缀无法区分两种编码。按 8 字节跳过它，直到出现非 ASCII 字节。
            let start = data.withUnsafeBytes { raw -> Int in
                var i = 0
                while i + 8 <= raw.count, raw.loadUnaligned(fromByteOffset: i, as: UInt64.self) & 0x8080808080808080 == 0 { i += 8 }
                return i
            }
            // 若样本切在 UTF-8 字符中间，向后补齐，不能丢掉末尾完整的国标汉字和换行。
            let sample = data.dropFirst(start), size = min(sample.count, 64 * 1024)
            let utf8 = (size...min(sample.count, size + 3)).contains { String(data: sample.prefix($0), encoding: .utf8) != nil }
            encoding = utf8 ? .utf8 : EditableTextDocument.chinese
        }
    }

    private func bytes(_ row: Int) -> Data {
        let start = Int(starts[row]), end = row + 1 < starts.count ? Int(starts[row + 1]) : data.count
        return data[(data.startIndex + start)..<(data.startIndex + end)]
    }

    func line(_ row: Int, limit: Int = 4_000) -> String {
        let all = bytes(row), prefix = all.prefix(limit * 4)
        // 截断可能正好落在一个多字节字符中间。最多回退三个字节，不把整行降级成乱码。
        for cut in 0...(prefix.count < all.count ? 3 : 0) {
            if let text = String(data: prefix.dropLast(cut), encoding: encoding) {
                return String(text.prefix(limit)).trimmingCharacters(in: .newlines)
            }
        }
        return String(String(decoding: prefix, as: UTF8.self).prefix(limit)).trimmingCharacters(in: .newlines)
    }

    func lines(containing query: String, limit: Int = 100_000) -> [Int] {
        guard !query.isEmpty, limit > 0 else { return [] }
        var found: [Int] = []
        // 先按字节找，纯英文查询忽略大小写时再逐行比较
        let needle = Data(query.data(using: encoding) ?? Data(query.utf8))
        let folded = query.lowercased() != query.uppercased()
        if !folded, encoding == .utf8 || encoding == EditableTextDocument.chinese {
            var from = data.startIndex + Int(starts[0]), row = 0
            while !Task.isCancelled, found.count < limit, let range = data.range(of: needle, in: from..<data.endIndex) {
                let at = UInt64(range.lowerBound - data.startIndex)
                while row + 1 < starts.count, starts[row + 1] <= at { row += 1 }
                if encoding == EditableTextDocument.chinese {
                    // GB18030 的尾字节也能组成另一个字。只对候选行检查字符边界，
                    // 误命中时从下个完整字符继续，不能跳过同一行后面的真命中。
                    var pos = max(from, data.startIndex + Int(starts[row]))
                    while pos < range.lowerBound {
                        if (0x81...0xfe).contains(data[pos]) {
                            pos += (0x30...0x39).contains(data[pos + 1]) ? 4 : 2
                        } else { pos += 1 }
                    }
                    if pos > range.lowerBound {
                        from = min(pos, data.endIndex)
                        continue
                    }
                }
                found.append(row)
                guard row + 1 < starts.count else { break }
                from = data.startIndex + Int(starts[row + 1])
            }
            return found
        }
        let lower = Array(query.lowercased().utf8), upper = Array(query.uppercased().utf8)
        guard encoding == .utf8, lower.count == upper.count, let first = lower.first, let other = upper.first else {
            for row in 0..<count { if Task.isCancelled || found.count >= limit { break }; if line(row, limit: .max / 8).range(of: query, options: .caseInsensitive) != nil { found.append(row) } }
            return found
        }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            for row in 0..<count {
                if row & 4095 == 0, Task.isCancelled { return }
                let end = (row + 1 < count ? Int(starts[row + 1]) : bytes.count) - lower.count
                var at = Int(starts[row])
                scan: while at <= end {
                    if bytes[at] == first || bytes[at] == other {
                        for offset in 1..<max(1, lower.count) where bytes[at + offset] != lower[offset] && bytes[at + offset] != upper[offset] { at += 1; continue scan }
                        found.append(row)
                        break
                    }
                    at += 1
                }
                if found.count >= limit { return }
            }
        }
        return found
    }
}

struct LargeTextView: View {
    let url: URL
    @StateObject private var session: LargeTextSession
    @FocusState private var focused: Bool

    init(url: URL) {
        self.url = url
        _session = StateObject(wrappedValue: LargeTextSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            VStack(spacing: 0) {
                ViewerBar {
                    Text(session.index.map { $0.readFailed ? "无法读取文件" : "\($0.count.formatted()) 行 · 只读" } ?? "正在读取…").font(.system(size: 12)).foregroundStyle(.secondary)
                    if session.findVisible {
                        ViewerSeparator()
                        TextField("查找", text: $session.query).textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 200).focused($focused)
                            .onSubmit { session.findNext() }.onExitCommand { session.findVisible = false }.onAppear { focused = true }
                        Text(session.searching ? "查找中…" : session.query.isEmpty ? "" : session.hits.isEmpty ? "无结果" : "\(session.current + 1)/\(session.hits.count.formatted())")
                            .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 60)
                        ViewerTool("chevron.up", "上一个（⇧⌘G）", disabled: session.hits.isEmpty) { session.findPrevious() }
                        ViewerTool("chevron.down", "下一个（⌘G）", disabled: session.hits.isEmpty) { session.findNext() }
                    }
                }
                if let index = session.index {
                    if index.readFailed { ContentUnavailableView("无法读取文件，请检查文件位置和访问权限", systemImage: "doc.badge.ellipsis") }
                    else { LineTable(index: index, session: session) }
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Color(nsColor: .markpeakPaper))
            .onChange(of: session.query) { session.search() }
        }
    }
}

private struct LineTable: NSViewRepresentable {
    let index: LineIndex
    @ObservedObject var session: LargeTextSession

    func makeCoordinator() -> Coordinator { Coordinator(index) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = CopyableTable()
        for (id, width) in [("n", 70.0), ("t", 6_000)] {
            let column = NSTableColumn(identifier: .init(id))
            column.width = width
            column.minWidth = 40
            table.addTableColumn(column)
        }
        table.headerView = nil
        table.allowsMultipleSelection = true
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.backgroundColor = .markpeakPaper
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.lines = { [index] in $0.map { index.line($0, limit: 1_000_000) }.joined(separator: "\n") }
        session.table = table
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView, context.coordinator.zoom != session.zoom else { return }
        context.coordinator.zoom = session.zoom
        table.rowHeight = (17 * session.zoom).rounded()
        table.reloadData()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let index: LineIndex
        var zoom: CGFloat = 0
        init(_ index: LineIndex) { self.index = index }
        func numberOfRows(in tableView: NSTableView) -> Int { index.count }
        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column else { return nil }
            let label = table.makeView(withIdentifier: column.identifier, owner: nil) as? NSTextField ?? {
                let created = NSTextField(labelWithString: "")
                created.identifier = column.identifier
                created.lineBreakMode = .byClipping
                return created
            }()
            let number = column.identifier.rawValue == "n"
            label.font = number ? .monospacedDigitSystemFont(ofSize: 10.5 * max(1, zoom), weight: .regular) : .monospacedSystemFont(ofSize: 12 * max(0.7, zoom), weight: .regular)
            label.textColor = number ? .tertiaryLabelColor : .labelColor
            label.alignment = number ? .right : .left
            label.stringValue = number ? "\(row + 1)" : index.line(row)
            return label
        }
    }
}

private final class CopyableTable: NSTableView {
    var lines: ((IndexSet) -> String)?
    @objc func copy(_ sender: Any?) {
        guard let text = lines?(selectedRowIndexes), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
