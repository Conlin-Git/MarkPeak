import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 内部文件树。NSOutlineView 只为看得见的行建视图，几万项也流畅
struct ArchiveOutline: NSViewRepresentable {
    @ObservedObject var session: ArchiveSession
    @ObservedObject private var settings = ReadingSettings.shared

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = NSOutlineView()
        for (id, title, width, minimum) in [("name", "名称", 160.0, 120.0), ("size", "大小", 66, 56), ("packed", "压缩后", 104, 60), ("date", "修改时间", 120, 80)] {
            let column = NSTableColumn(identifier: .init(id))
            (column.title, column.width, column.minWidth) = (title, width, minimum)
            if id == "size" || id == "packed" { column.headerCell.alignment = .right }
            view.addTableColumn(column)
        }
        view.outlineTableColumn = view.tableColumns[0]
        view.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        view.rowHeight = 24
        view.intercellSpacing = NSSize(width: 6, height: 0)
        view.style = .fullWidth
        view.indentationPerLevel = 14
        view.allowsMultipleSelection = true
        view.usesAlternatingRowBackgroundColors = false
        view.setDraggingSourceOperationMask(.copy, forLocal: false)
        view.dataSource = context.coordinator
        view.delegate = context.coordinator
        let menu = NSMenu()
        menu.delegate = context.coordinator
        view.menu = menu
        context.coordinator.view = view
        let scroll = NSScrollView()
        scroll.documentView = view
        (scroll.hasVerticalScroller, scroll.hasHorizontalScroller, scroll.autohidesScrollers) = (true, true, true)
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.view?.backgroundColor = .markpeakPaper
        context.coordinator.refresh()
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate, NSFilePromiseProviderDelegate {
        private let session: ArchiveSession
        weak var view: NSOutlineView?
        private var nodes: [ArchiveNode] = []
        private var searching = false
        private let dates: DateFormatter = {
            let formatter = DateFormatter()
            (formatter.dateStyle, formatter.timeStyle) = (.short, .short)
            return formatter
        }()
        nonisolated private let queue: OperationQueue = {
            let queue = OperationQueue()
            queue.qualityOfService = .userInitiated
            return queue
        }()

        init(_ session: ArchiveSession) { self.session = session }

        func refresh() {
            guard let view else { return }
            let next = session.results ?? session.root.children
            guard next.count != nodes.count || searching != (session.results != nil) || zip(next, nodes).contains(where: { $0 !== $1 }) else { return }
            (nodes, searching) = (next, session.results != nil)
            view.tableColumn(withIdentifier: .init("packed"))?.isHidden = session.root.packed == nil
            view.reloadData()
            if !searching {
                // 顶层只有一个文件夹时直接展开
                var only = nodes.count == 1 ? nodes[0] : nil
                while let folder = only, folder.isFolder { view.expandItem(folder); only = folder.children.count == 1 ? folder.children[0] : nil }
            }
        }

        private func children(_ item: Any?) -> [ArchiveNode] { (item as? ArchiveNode)?.children ?? nodes }
        func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
        func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
        func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { !(item as! ArchiveNode).children.isEmpty }

        func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
            guard let id = column?.identifier, let node = item as? ArchiveNode else { return nil }
            if id.rawValue == "name" {
                let cell = view.makeView(withIdentifier: id, owner: nil) as? NameCell ?? NameCell(id)
                cell.show(node, folder: searching ? node.folderPath : "")
                return cell
            }
            let cell = view.makeView(withIdentifier: id, owner: nil) as? TextCell ?? TextCell(id, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular), alignment: id.rawValue == "date" ? .left : .right)
            let label = cell.label
            label.textColor = .secondaryLabelColor
            switch id.rawValue {
            case "size": label.stringValue = node.entry?.size == nil && !node.isFolder ? "未知" : node.isFolder && node.count == 0 ? "" : node.size.formatted(.byteCount(style: .file))
            case "packed": label.stringValue = Self.packed(node)
            default: label.stringValue = node.entry?.modified.map(dates.string) ?? ""
            }
            return cell
        }

        static func packed(_ node: ArchiveNode) -> String {
            guard let packed = node.packed, !node.isFolder || node.count > 0 else { return "" }
            let size = packed.formatted(.byteCount(style: .file))
            return node.size > packed ? size + " · " + (Double(packed) / Double(node.size)).formatted(.percent.precision(.fractionLength(0))) : size
        }

        func outlineView(_ view: NSOutlineView, typeSelectStringFor column: NSTableColumn?, item: Any) -> String? { (item as? ArchiveNode)?.name }
        func outlineViewSelectionDidChange(_ notification: Notification) { session.select(selected) }

        private var selected: [ArchiveNode] { view.map { view in view.selectedRowIndexes.compactMap { view.item(atRow: $0) as? ArchiveNode } } ?? [] }

        // MARK: 右键菜单

        private var clicked: [ArchiveNode] {
            guard let view, view.clickedRow >= 0, let node = view.item(atRow: view.clickedRow) as? ArchiveNode else { return [] }
            return selected.contains(node) ? selected : [node]
        }
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard !clicked.isEmpty else { return }
            menu.addItem(withTitle: clicked.count > 1 ? "解压这 \(clicked.count) 项…" : "解压「\(clicked[0].name)」…", action: #selector(extractClicked), keyEquivalent: "").target = self
        }
        @objc private func extractClicked() { session.chooseFolder(for: clicked) }

        // MARK: 拖出

        func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
            guard let node = item as? ArchiveNode else { return nil }
            let type = node.isFolder ? UTType.folder : UTType(filenameExtension: (node.name as NSString).pathExtension) ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
            provider.userInfo = node
            return provider
        }
        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { (provider.userInfo as? ArchiveNode)?.name ?? "未命名" }
        nonisolated func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }
        nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
            guard let node = provider.userInfo as? ArchiveNode else { completionHandler(ArchiveError.missing); return }
            Task { @MainActor in
                do { try await session.export(node, to: url); completionHandler(nil) } catch { completionHandler(error) }
            }
        }
    }
}

private final class NameCell: NSTableCellView {
    private let icon = NSImageView(), label = NSTextField(labelWithString: ""), lock = NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "已加密")!)

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        lock.symbolConfiguration = .init(pointSize: 9, weight: .regular)
        lock.contentTintColor = .tertiaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: 12.5)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [icon, label, lock])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -2),
                                     stack.centerYAnchor.constraint(equalTo: centerYAnchor), icon.widthAnchor.constraint(equalToConstant: 16)])
        (textField, imageView) = (label, icon)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    func show(_ node: ArchiveNode, folder: String) {
        let symbol = node.isFolder ? "folder" : { if case .symlink = node.entry?.kind { return "link" }; return (FileKindRouter.kind(named: node.name) ?? .quickLook).symbol }()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let text = NSMutableAttributedString(string: node.name, attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.labelColor])
        if !folder.isEmpty { text.append(NSAttributedString(string: "  " + folder, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])) }
        label.attributedStringValue = text
        toolTip = node.path
        lock.isHidden = !node.isEncrypted
    }
}
