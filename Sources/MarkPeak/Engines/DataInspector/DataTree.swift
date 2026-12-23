import AppKit
import SwiftUI

/// 树上的一项。内容都在用到时才算，几十万行的日志也只为看得见的行花时间
class DataNode: NSObject {
    var key: String { "" }
    var type: String { "" }
    /// 单行显示
    var value: String { "" }
    /// 复制用的完整内容
    var copied: String { value }
    var path: String { key }
    var isContainer: Bool { false }
    var children: [DataNode] { [] }
    var isBroken: Bool { false }
}

enum DataClipboard {
    /// 测试时换成单独的剪贴板
    nonisolated(unsafe) static var board = NSPasteboard.general
    static func copy(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

/// 键、类型、值三列的折叠树
struct DataOutline: NSViewRepresentable {
    let count: Int
    /// 内容换了就加一
    let version: Int
    var keyTitle = "键"
    var showsPath = false
    var expandsFirst = false
    let node: (Int) -> DataNode
    var select: (DataNode?) -> Void = { _ in }
    var ready: (NSOutlineView) -> Void = { _ in }
    @ObservedObject private var settings = ReadingSettings.shared

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = CopyOutline()
        for (id, title, width) in [("key", keyTitle, 260.0), ("type", "类型", 70), ("value", "值", 480)] {
            let column = NSTableColumn(identifier: .init(id))
            (column.title, column.width, column.minWidth) = (title, width, 50)
            view.addTableColumn(column)
        }
        view.outlineTableColumn = view.tableColumns[0]
        view.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        (view.rowHeight, view.style, view.indentationPerLevel) = (22, .fullWidth, 14)
        (view.dataSource, view.delegate) = (context.coordinator, context.coordinator)
        view.copying = { [weak coordinator = context.coordinator] in coordinator?.copyValue() }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        view.menu = menu
        context.coordinator.view = view
        ready(view)
        let scroll = NSScrollView()
        scroll.documentView = view
        (scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers, scroll.drawsBackground) = (true, true, true, false)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = context.coordinator.view else { return }
        view.backgroundColor = .markpeakPaper
        guard context.coordinator.version != version else { return }
        context.coordinator.version = version
        context.coordinator.cache = Array(repeating: nil, count: count)
        view.reloadData()
        if expandsFirst, count > 0 { view.expandItem(view.item(atRow: 0)) }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        var parent: DataOutline
        var version = -1
        var cache: [DataNode?] = []
        weak var view: NSOutlineView?
        init(_ parent: DataOutline) { self.parent = parent }

        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { (item as? DataNode)?.children.count ?? cache.count }
        func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let node = item as? DataNode { return node.children[index] }
            if let ready = cache[index] { return ready }
            let created = parent.node(index)
            cache[index] = created
            return created
        }
        func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? DataNode)?.isContainer == true }

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let id = column?.identifier, let node = item as? DataNode else { return nil }
            let cell = view.makeView(withIdentifier: id, owner: nil) as? TextCell ?? TextCell(id, font: id.rawValue == "value" ? .monospacedSystemFont(ofSize: 11.5, weight: .regular) : .systemFont(ofSize: 12))
            let label = cell.label
            switch id.rawValue {
            case "key":
                let whole = parent.showsPath && view.parent(forItem: item) == nil
                label.stringValue = whole ? node.path : node.key
                label.lineBreakMode = whole ? .byTruncatingHead : .byTruncatingTail
                label.textColor = .labelColor
                label.toolTip = node.path
            case "type": label.stringValue = node.type; label.textColor = .secondaryLabelColor
            default:
                label.stringValue = node.value
                label.textColor = node.isBroken ? .systemRed : node.isContainer ? .secondaryLabelColor : .labelColor
                label.toolTip = node.value.count > 60 ? String(node.value.prefix(1_000)) : nil
            }
            return cell
        }
        func outlineView(_ view: NSOutlineView, typeSelectStringFor column: NSTableColumn?, item: Any) -> String? { (item as? DataNode)?.key }
        func outlineViewSelectionDidChange(_ notification: Notification) { parent.select(selected) }

        private var selected: DataNode? { view.flatMap { $0.selectedRow < 0 ? nil : $0.item(atRow: $0.selectedRow) as? DataNode } }
        private var clicked: DataNode? { view.flatMap { $0.clickedRow < 0 ? nil : $0.item(atRow: $0.clickedRow) as? DataNode } }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard clicked != nil else { return }
            menu.addItem(withTitle: "复制键路径", action: #selector(copyPath), keyEquivalent: "").target = self
            menu.addItem(withTitle: "复制值", action: #selector(copyValue), keyEquivalent: "").target = self
        }
        @objc func copyPath() { (clicked ?? selected).map { DataClipboard.copy($0.path) } }
        @objc func copyValue() { (clicked ?? selected).map { DataClipboard.copy($0.copied) } }
    }
}

private final class CopyOutline: NSOutlineView {
    var copying: () -> Void = {}
    @objc func copy(_ sender: Any?) { copying() }
}

/// 表格：行内容由调用方按需给出
struct DataGrid: NSViewRepresentable {
    struct Cell { var text: String; var muted = false; var broken = false }

    let columns: [String]
    let rows: Int
    let version: Int
    let number: (Int) -> String
    let cell: (Int, Int) -> Cell
    var sorted: (column: Int, ascending: Bool)?
    var sort: ((Int) -> Void)?
    var ready: (NSTableView) -> Void = { _ in }
    @ObservedObject private var settings = ReadingSettings.shared

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = CopyTable()
        (view.rowHeight, view.style, view.allowsMultipleSelection, view.columnAutoresizingStyle) = (22, .fullWidth, true, .noColumnAutoresizing)
        view.gridStyleMask = [.solidVerticalGridLineMask]
        (view.dataSource, view.delegate) = (context.coordinator, context.coordinator)
        view.copying = { [weak coordinator = context.coordinator] in coordinator?.copyRows() }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        view.menu = menu
        context.coordinator.view = view
        ready(view)
        let scroll = NSScrollView()
        scroll.documentView = view
        (scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers, scroll.drawsBackground) = (true, true, true, false)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        // 表头先到、数据后到，有了数据再按内容定一次列宽
        let changed = coordinator.version != version, rebuilt = coordinator.columns != columns || !coordinator.sized && rows > 0
        coordinator.parent = self
        guard let view = coordinator.view else { return }
        view.backgroundColor = .markpeakPaper
        view.gridColor = .markpeakDivider
        if rebuilt { coordinator.rebuild() }
        coordinator.mark()
        guard changed || rebuilt else { return }
        coordinator.version = version
        view.reloadData()
        if !rebuilt, view.numberOfRows > 0 { view.scrollRowToVisible(0) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: DataGrid
        var version = -1
        var columns: [String] = []
        var sized = false
        weak var view: NSTableView?
        init(_ parent: DataGrid) { self.parent = parent }

        func rebuild() {
            guard let view else { return }
            (columns, sized) = (parent.columns, parent.rows > 0)
            view.tableColumns.forEach(view.removeTableColumn)
            let line = NSTableColumn(identifier: .init("#"))
            line.title = ""
            view.addTableColumn(line)
            for (index, name) in columns.enumerated() {
                let column = NSTableColumn(identifier: .init("\(index)"))
                // 按表头和前几十行估算宽度
                let longest = (0..<min(40, parent.rows)).reduce(name.count + 3) { max($0, parent.cell($1, index).text.prefix(60).reduce(0) { $0 + ($1.isASCII ? 1 : 2) }) }
                (column.title, column.width, column.minWidth, column.maxWidth) = (name, min(320, max(70, CGFloat(longest) * 7 + 14)), 40, 3_000)
                column.headerToolTip = parent.sort == nil ? name : name + "，点击排序"
                view.addTableColumn(column)
            }
        }

        /// 行号列的宽度和排序标记
        func mark() {
            guard let view else { return }
            if parent.rows > 0 { view.tableColumns.first?.width = max(40, CGFloat(parent.number(parent.rows - 1).count) * 7 + 14) }
            for column in view.tableColumns {
                let active = parent.sorted.map { "\($0.column)" == column.identifier.rawValue } == true
                view.setIndicatorImage(active ? NSImage(named: parent.sorted!.ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") : nil, in: column)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.rows }
        func tableView(_ view: NSTableView, didClick column: NSTableColumn) { Int(column.identifier.rawValue).map { parent.sort?($0) } }
        func tableView(_ view: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let id = column?.identifier, row < parent.rows else { return nil }
            let number = id.rawValue == "#"
            let view = view.makeView(withIdentifier: id, owner: nil) as? TextCell
                ?? TextCell(id, font: number ? .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular) : .systemFont(ofSize: 12), alignment: number ? .right : .left)
            let label = view.label
            guard let index = Int(id.rawValue) else {
                label.stringValue = parent.number(row)
                label.textColor = .tertiaryLabelColor
                return view
            }
            let cell = parent.cell(row, index)
            label.stringValue = cell.text.count > 500 ? String(cell.text.prefix(500)) : cell.text
            label.textColor = cell.broken ? .systemRed : cell.muted ? .tertiaryLabelColor : .labelColor
            label.toolTip = cell.text.count > 30 ? String(cell.text.prefix(1_000)) : nil
            return view
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let view, view.clickedRow >= 0 else { return }
            if view.clickedColumn > 0 { menu.addItem(withTitle: "复制单元格", action: #selector(copyCell), keyEquivalent: "").target = self }
            menu.addItem(withTitle: view.selectedRowIndexes.contains(view.clickedRow) && view.selectedRowIndexes.count > 1 ? "复制选中的行" : "复制这一行", action: #selector(copyRows), keyEquivalent: "").target = self
        }
        @objc private func copyCell() {
            guard let view, view.clickedRow >= 0, view.clickedColumn > 0, let index = Int(view.tableColumns[view.clickedColumn].identifier.rawValue) else { return }
            DataClipboard.copy(parent.cell(view.clickedRow, index).text)
        }
        @objc func copyRows() {
            guard let view else { return }
            let rows = view.clickedRow >= 0 && !view.selectedRowIndexes.contains(view.clickedRow) ? IndexSet(integer: view.clickedRow) : view.selectedRowIndexes
            guard !rows.isEmpty else { return }
            DataClipboard.copy(rows.map { row in columns.indices.map { parent.cell(row, $0).text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\t") }.joined(separator: "\n"))
        }
    }
}

private final class CopyTable: NSTableView {
    var copying: () -> Void = {}
    @objc func copy(_ sender: Any?) { copying() }
}
