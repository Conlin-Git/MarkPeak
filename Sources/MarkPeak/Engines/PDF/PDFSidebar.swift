import AppKit
import PDFKit
import SwiftUI

struct PDFSidebar: View {
    @ObservedObject var session: PDFSession

    var body: some View {
        VStack(spacing: 0) {
            Picker("侧栏内容", selection: Binding(get: { session.pane ?? .pages }, set: { session.pane = $0 })) {
                Text("缩略图").tag(PDFSession.Pane.pages)
                Text("目录").tag(PDFSession.Pane.outline)
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 9)
            if session.pane == .outline {
                if session.outline.isEmpty {
                    Text("这份文件没有目录").font(.system(size: 12)).foregroundStyle(.secondary).frame(maxHeight: .infinity)
                } else { PDFOutlineList(session: session) }
            } else {
                PDFPageGrid(session: session)
                if session.canEdit || session.isBusy {
                    Divider()
                    HStack(spacing: 2) {
                        ViewerTool("rotate.right", "顺时针旋转选中页", disabled: !session.canEdit) { session.rotate(session.targetPages, by: 90) }
                        ViewerTool("trash", "删除选中页（⌫）", disabled: !session.canEdit) { session.delete(session.targetPages) }
                        ViewerTool("doc.badge.plus", "插入其他 PDF", disabled: !session.canEdit) { session.chooseMerge() }
                        ViewerTool("square.and.arrow.up", "导出选中页") { session.exportPages() }
                    }
                    .frame(height: 38)
                }
            }
        }
        .frame(width: 196)
        .background(Color(nsColor: .markpeakEditorBackground))
    }
}

private struct PDFOutlineList: View {
    @ObservedObject var session: PDFSession

    var body: some View {
        List(session.outline, children: \.children) { item in
            Button { session.canvas?.go(to: item.node) } label: {
                HStack(spacing: 6) {
                    Text(item.title).lineLimit(2).foregroundStyle(item.page == nil && item.node.action == nil ? .secondary : .primary)
                    Spacer(minLength: 4)
                    if let page = item.page { Text("\(page + 1)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary) }
                }
                .font(.system(size: 12)).contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointingHandCursor()
        }
        .listStyle(.sidebar).scrollContentBackground(.hidden)
    }
}

/// 缩略图：点击跳转，可多选，拖动排序，也可以把别的 PDF 从访达拖进来
struct PDFPageGrid: NSViewRepresentable {
    @ObservedObject var session: PDFSession
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator(session) }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let grid = PageCollectionView(session)
        let flow = NSCollectionViewFlowLayout()
        flow.itemSize = PageItem.size
        flow.minimumLineSpacing = 6
        flow.sectionInset = NSEdgeInsets(top: 4, left: 10, bottom: 12, right: 10)
        grid.collectionViewLayout = flow
        grid.register(PageItem.self, forItemWithIdentifier: PageItem.name)
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.clear]
        grid.dataSource = coordinator
        grid.delegate = coordinator
        grid.registerForDraggedTypes([.pdfPageIndex, .fileURL])
        grid.setDraggingSourceOperationMask(.move, forLocal: true)
        coordinator.grid = grid
        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) { context.coordinator.update(night: session.night && colorScheme == .dark) }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        let session: PDFSession
        weak var grid: NSCollectionView?
        private var version = -1
        private var current = -1
        private var night = false
        private let cache = NSCache<PDFPage, NSImage>()
        /// PDFPage 逐张画，不和显示抢线程
        private static let queue = DispatchQueue(label: "com.conlin.MarkPeak.pdf-thumbnails", qos: .userInitiated)

        init(_ session: PDFSession) {
            self.session = session
            super.init()
            cache.countLimit = 300
            NotificationCenter.default.addObserver(self, selector: #selector(redrawn), name: .pdfPageRedrawn, object: nil)
        }

        func update(night: Bool) {
            guard let grid else { return }
            if version != session.pagesVersion || self.night != night {
                let picked = session.pickedPages
                version = session.pagesVersion
                self.night = night
                cache.removeAllObjects()
                grid.reloadData()
                // 移动或旋转以后仍选中同样的页
                let paths = Set(picked.compactMap { page in session.document.map { $0.index(for: page) } }.filter { $0 != NSNotFound }.map { IndexPath(item: $0, section: 0) })
                grid.selectionIndexPaths = paths
                session.pickedPages = paths.compactMap { session.document?.page(at: $0.item) }
                current = -1
            }
            guard current != session.pageIndex, session.pageIndex < grid.numberOfItems(inSection: 0) else { return }
            current = session.pageIndex
            let path = IndexPath(item: current, section: 0)
            for case let item as PageItem in grid.visibleItems() { item.isCurrent = grid.indexPath(for: item) == path }
            // 多选时不打乱选择
            if grid.selectionIndexPaths.count <= 1 {
                grid.selectionIndexPaths = [path]
                session.pickedPages = [session.document?.page(at: current)].compactMap { $0 }
            }
            if let frame = grid.layoutAttributesForItem(at: path)?.frame, !grid.visibleRect.contains(frame) { grid.scrollToItems(at: [path], scrollPosition: .nearestHorizontalEdge.union(.centeredVertically)) }
        }

        @objc private func redrawn(_ note: Notification) {
            guard let page = note.object as? PDFPage, let index = session.document?.index(for: page), index != NSNotFound else { return }
            cache.removeObject(forKey: page)
            if let item = grid?.item(at: index) as? PageItem { draw(page, in: item) }
        }

        func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { session.document?.pageCount ?? 0 }

        func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
            let item = view.makeItem(withIdentifier: PageItem.name, for: path) as! PageItem
            item.number = path.item + 1
            item.isCurrent = path.item == session.pageIndex
            item.setNight(night)
            if let page = session.document?.page(at: path.item) { draw(page, in: item) }
            return item
        }

        private struct Job: @unchecked Sendable { let page: PDFPage; let item: PageItem }

        private func draw(_ page: PDFPage, in item: PageItem) {
            item.page = page
            if let ready = cache.object(forKey: page) { item.picture = ready; return }
            let job = Job(page: page, item: item), scale = grid?.window?.backingScaleFactor ?? 2
            Self.queue.async { [weak self] in
                // 排队期间已经滚走或删掉的不画
                guard DispatchQueue.main.sync(execute: { job.item.page === job.page && job.page.document != nil }) else { return }
                let size = CGSize(width: PageItem.picture.width * scale, height: PageItem.picture.height * scale)
                let image = autoreleasepool { job.page.thumbnail(of: size, for: .cropBox) }
                DispatchQueue.main.async {
                    self?.cache.setObject(image, forKey: job.page)
                    if job.item.page === job.page { job.item.picture = image }
                }
            }
        }

        func collectionView(_ view: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) {
            picked()
            if paths.count == 1, let index = paths.first?.item, let page = session.document?.page(at: index) {
                current = index
                session.canvas?.go(to: page)
            }
        }
        func collectionView(_ view: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { picked() }
        private func picked() { session.pickedPages = (grid?.selectionIndexPaths ?? []).sorted().compactMap { session.document?.page(at: $0.item) } }

        // MARK: 拖动

        func collectionView(_ view: NSCollectionView, canDragItemsAt paths: Set<IndexPath>, with event: NSEvent) -> Bool { session.canEdit }

        func collectionView(_ view: NSCollectionView, pasteboardWriterForItemAt path: IndexPath) -> NSPasteboardWriting? {
            let item = NSPasteboardItem()
            item.setString(String(path.item), forType: .pdfPageIndex)
            return item
        }

        func collectionView(_ view: NSCollectionView, validateDrop info: NSDraggingInfo, proposedIndexPath path: AutoreleasingUnsafeMutablePointer<NSIndexPath>, dropOperation operation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            guard session.canEdit else { return [] }
            operation.pointee = .before
            if info.draggingSource as? NSCollectionView === view { return .move }
            return files(info).isEmpty ? [] : .copy
        }

        func collectionView(_ view: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath path: IndexPath, dropOperation operation: NSCollectionView.DropOperation) -> Bool {
            if info.draggingSource as? NSCollectionView === view {
                let indexes = (info.draggingPasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .pdfPageIndex).flatMap(Int.init) }.sorted()
                let pages = indexes.compactMap { session.document?.page(at: $0) }
                session.pickedPages = pages
                session.move(pages, to: path.item)
            } else { session.merge(files(info), at: path.item) }
            return true
        }

        private func files(_ info: NSDraggingInfo) -> [URL] {
            (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingContentsConformToTypes: ["com.adobe.pdf"]]) as? [URL]) ?? []
        }
    }
}

private extension NSPasteboard.PasteboardType { static let pdfPageIndex = Self("com.conlin.anypeak.pdf-page") }

private final class PageCollectionView: NSCollectionView {
    private let session: PDFSession
    init(_ session: PDFSession) {
        self.session = session
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    override func keyDown(with event: NSEvent) {
        if [51, 117].contains(event.keyCode) { session.delete(session.targetPages) } else { super.keyDown(with: event) }
    }
    @objc func undo(_ sender: Any?) { session.undo() }
    @objc func redo(_ sender: Any?) { session.redo() }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        if !selectionIndexPaths.contains(path) {
            selectionIndexPaths = [path]
            session.pickedPages = [session.document?.page(at: path.item)].compactMap { $0 }
        }
        let menu = NSMenu(), session = session
        if session.canEdit {
            menu.addItem(ActionItem("顺时针旋转") { session.rotate(session.targetPages, by: 90) })
            menu.addItem(ActionItem("逆时针旋转") { session.rotate(session.targetPages, by: -90) })
            menu.addItem(.separator())
            menu.addItem(ActionItem("插入其他 PDF…") { session.chooseMerge() })
        }
        menu.addItem(ActionItem("导出选中页…") { session.exportPages() })
        if session.canEdit {
            menu.addItem(.separator())
            menu.addItem(ActionItem("删除") { session.delete(session.targetPages) })
        }
        return menu
    }
}

final class PageItem: NSCollectionViewItem {
    static let name = NSUserInterfaceItemIdentifier("PageItem")
    static let picture = CGSize(width: 112, height: 144)
    static let size = CGSize(width: 150, height: 174)
    var page: PDFPage?
    var number = 0 { didSet { label.stringValue = "\(number)" } }
    var isCurrent = false { didSet { refresh() } }
    var picture: NSImage? {
        didSet {
            pictureView.image = picture
            guard let size = picture?.size, size.width > 0, size.height > 0 else { return }
            let scale = min(Self.picture.width / size.width, Self.picture.height / size.height)
            let fitted = CGSize(width: size.width * scale, height: size.height * scale)
            pictureView.frame = CGRect(x: (Self.size.width - fitted.width) / 2, y: 22 + (Self.picture.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
        }
    }
    override var isSelected: Bool { didSet { refresh() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { refresh() } }

    private let pictureView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let back = NSView()

    override func loadView() {
        view = NSView(frame: CGRect(origin: .zero, size: Self.size))
        back.frame = view.bounds.insetBy(dx: 8, dy: 0)
        back.wantsLayer = true
        back.layer?.cornerRadius = 8
        pictureView.imageScaling = .scaleProportionallyUpOrDown
        pictureView.wantsLayer = true
        pictureView.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = .black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 3
            shadow.shadowOffset = CGSize(width: 0, height: -1)
            return shadow
        }()
        label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        label.alignment = .center
        label.frame = CGRect(x: 0, y: 3, width: Self.size.width, height: 14)
        [back, pictureView, label].forEach(view.addSubview)
        refresh()
    }

    func setNight(_ on: Bool) {
        pictureView.layerUsesCoreImageFilters = on
        pictureView.contentFilters = on ? PDFTextView.nightFilters : []
    }

    private func refresh() {
        let accent = NSColor.controlAccentColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            back.layer?.backgroundColor = (isSelected || highlightState == .forSelection ? accent.withAlphaComponent(0.2) : .clear).cgColor
        }
        label.textColor = isCurrent ? accent : .secondaryLabelColor
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        page = nil
        pictureView.image = nil
    }
}
