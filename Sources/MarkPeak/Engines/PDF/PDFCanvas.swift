import AppKit
import CoreImage
import PDFKit
import SwiftUI

struct PDFCanvas: NSViewRepresentable {
    @ObservedObject var session: PDFSession
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> PDFCanvasView {
        let view = PDFCanvasView(session)
        session.canvas = view
        return view
    }

    func updateNSView(_ view: PDFCanvasView, context: Context) {
        view.show(session.document, layout: session.layout, night: session.night && colorScheme == .dark)
    }
}

/// PDFView 上面盖一层，签名的拖动缩放和选中框都在上层处理，文字选择和链接仍由 PDFView 处理
final class PDFCanvasView: NSView, NSPopoverDelegate, PDFViewDelegate {
    let session: PDFSession
    let pdf: PDFTextView
    private let overlay: PDFOverlay
    private var popover: NSPopover?
    private var draft: PDFNoteDraft?
    private var shownMatch: PDFSelection?
    /// 刚换上的文档，等有了尺寸再滚到第一页顶端
    private var isFresh = false

    init(_ session: PDFSession) {
        self.session = session
        pdf = PDFTextView(session)
        overlay = PDFOverlay(session, pdf)
        super.init(frame: .zero)
        pdf.displaysPageBreaks = true
        pdf.autoScales = true
        pdf.backgroundColor = .clear
        pdf.delegate = self
        for view in [pdf, overlay] {
            view.autoresizingMask = [.width, .height]
            addSubview(view)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdf)
        center.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: pdf)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 系统会留着关掉的窗口，里面的文档和页面图块要主动放掉
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if let window { NotificationCenter.default.addObserver(self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: window) }
        // 一打开就能用键盘翻页，撤销也沿响应链找到这里
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.firstResponder === window || window.firstResponder == nil else { return }
            self.focus()
        }
    }

    @objc private func windowClosed() {
        session.close()
        show(nil, layout: session.layout, night: false)
    }

    func focus() { window?.makeFirstResponder(pdf) }

    func show(_ document: PDFDocument?, layout: PDFSession.Layout, night: Bool) {
        if pdf.document !== document {
            pdf.document = document
            shownMatch = nil
            isFresh = document != nil
            needsLayout = true
            // 滚动时选中框要跟着走。换文档或显示方式后滚动视图可能重建
            watchScrolling()
        }
        if pdf.displayMode != layout.mode {
            let page = pdf.currentPage
            pdf.displayMode = layout.mode
            page.map(pdf.go(to:))
            watchScrolling()
        }
        overlay.needsDisplay = true
        pdf.setNight(night)
    }

    override func layout() {
        super.layout()
        guard isFresh, bounds.width > 1, let page = pdf.document?.page(at: 0) else { return }
        isFresh = false
        pdf.layoutDocumentView()
        show(top: page)
    }

    private func show(top page: PDFPage) {
        let box = page.bounds(for: .cropBox)
        // 画面上的左上角，页面带旋转时在页面坐标里是另一个角
        let corner = [CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY)][page.rotation / 90 % 4]
        pdf.go(to: PDFDestination(page: page, at: corner))
    }

    private func watchScrolling() {
        guard let clip = pdf.documentView?.enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func scrolled() { overlay.needsDisplay = true }
    @objc private func pageChanged() {
        guard let document = pdf.document, let page = pdf.currentPage else { return }
        let index = document.index(for: page)
        if index != NSNotFound, session.pageIndex != index { session.pageIndex = index }
    }
    @objc private func scaleChanged() {
        overlay.needsDisplay = true
        if session.scale != pdf.scaleFactor { session.scale = pdf.scaleFactor }
    }

    // MARK: 会话调用

    var selection: PDFSelection? { pdf.currentSelection.flatMap { $0.string?.isEmpty == false ? $0 : nil } }
    func clearSelection() { pdf.clearSelection() }

    func annotationsChanged(on page: PDFPage) {
        pdf.annotationsChanged(on: page)
        overlay.needsDisplay = true
    }

    var currentPage: PDFPage? { pdf.currentPage }

    func layoutChanged(keeping page: PDFPage?) {
        pdf.layoutDocumentView()
        overlay.needsDisplay = true
        if let page, let document = pdf.document, document.index(for: page) != NSNotFound { show(top: page) }
        pageChanged()
    }

    func zoom(by factor: CGFloat) { zoom(to: pdf.scaleFactor * factor) }
    func zoom(to scale: CGFloat) { pdf.scaleFactor = min(pdf.maxScaleFactor, max(pdf.minScaleFactor, scale)) }
    func zoomToFit(width: Bool) {
        guard !width, let page = pdf.currentPage else { pdf.autoScales = true; return }
        let size = pdf.rowSize(for: page)
        guard size.height > 0, size.width > 0 else { return }
        zoom(to: min(bounds.height / size.height, bounds.width / size.width) * pdf.scaleFactor * 0.98)
        pdf.go(to: page)
    }

    func go(to page: PDFPage) { pdf.go(to: page) }
    func go(to node: PDFOutline) {
        if let destination = node.destination { pdf.go(to: destination) } else if let action = node.action { pdf.perform(action) }
    }

    struct Position { let index: Int, point: CGPoint?, scale: CGFloat, fits: Bool }
    var position: Position? {
        guard let page = pdf.currentPage, let document = pdf.document else { return nil }
        return Position(index: document.index(for: page), point: pdf.currentDestination?.point, scale: pdf.scaleFactor, fits: pdf.autoScales)
    }
    func restore(_ position: Position) {
        show(session.document, layout: session.layout, night: pdf.night)
        isFresh = false
        guard let page = pdf.document?.page(at: min(position.index, (pdf.document?.pageCount ?? 1) - 1)) else { return }
        if !position.fits { pdf.scaleFactor = position.scale }
        if let point = position.point { pdf.go(to: PDFDestination(page: page, at: point)) } else { show(top: page) }
    }

    /// 当前页看得见的部分的中心，页面坐标
    func visibleCenter() -> (PDFPage, CGPoint)? {
        guard let page = pdf.page(for: CGPoint(x: bounds.midX, y: bounds.midY), nearest: true) else { return nil }
        let visible = pdf.convert(page.bounds(for: .cropBox), from: page).intersection(bounds)
        let middle = visible.isEmpty ? CGPoint(x: bounds.midX, y: bounds.midY) : CGPoint(x: visible.midX, y: visible.midY)
        return (page, pdf.convert(middle, to: page))
    }

    func showMatches(_ matches: [PDFSelection], current: PDFSelection?) {
        for match in matches { match.color = match === current ? NSColor.systemOrange.withAlphaComponent(0.75) : NSColor.systemYellow.withAlphaComponent(0.45) }
        pdf.highlightedSelections = matches.isEmpty ? nil : matches
        if let current, current !== shownMatch { pdf.go(to: current) }
        shownMatch = current
    }

    /// 不实现的话 PDFKit 会直接打开任何地址
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) { session.follow(url) }

    // MARK: 批注说明

    func selectionChanged() {
        overlay.needsDisplay = true
        if session.selected == nil { finishEditing() }
    }

    func editNote() {
        guard let annotation = session.selected, annotation.isMarkup, let page = annotation.page, window != nil else { return }
        finishEditing()
        let draft = PDFNoteDraft(annotation)
        self.draft = draft
        let created = NSPopover()
        created.behavior = .transient
        created.delegate = self
        created.contentViewController = NSHostingController(rootView: PDFNoteEditor(session: session, draft: draft))
        let anchor = pdf.convert(annotation.bounds, from: page).intersection(bounds)
        created.show(relativeTo: anchor.isEmpty ? CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1) : anchor, of: overlay, preferredEdge: .maxY)
        popover = created
    }

    /// 写盘前把正在拖动的签名和正在输入的说明都落实
    func commitChanges() {
        overlay.endDrag()
        finishEditing()
    }

    /// 关闭说明框，把输入的文字写进批注。整段输入算一步撤销
    func finishEditing() {
        guard let draft else { return }
        self.draft = nil
        session.setText(draft.text, of: draft.annotation)
        popover?.close()
        popover = nil
        if session.selected === draft.annotation { session.select(nil) }
        focus()
    }

    func popoverWillClose(_ notification: Notification) {
        if notification.object as? NSPopover === popover { finishEditing() }
    }
}

/// 文字选择、链接、滚动都用系统的，只补上标注、点选批注和快捷键
final class PDFTextView: PDFView {
    let session: PDFSession
    private(set) var night = false
    /// 按下的位置，松手处理后清空
    private var press: CGPoint?

    init(_ session: PDFSession) {
        self.session = session
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    /// 反色后再转半圈色相：纸变深灰、字变浅灰，红蓝等颜色大致不变
    func setNight(_ on: Bool) {
        guard let view = documentView, on != night || (on && view.contentFilters.isEmpty) else { return }
        night = on
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        view.contentFilters = on ? Self.nightFilters : []
    }

    /// 图层滤镜按线性亮度计算，先换成人眼感受的数值再反色，否则浅灰底会明显发亮
    static var nightFilters: [CIFilter] {
        let slope = -0.78, white = 0.89
        return [
            CIFilter(name: "CILinearToSRGBToneCurve"),
            CIFilter(name: "CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: slope, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: slope, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: slope, w: 0),
                "inputBiasVector": CIVector(x: white, y: white, z: white, w: 0),
            ]),
            CIFilter(name: "CIHueAdjust", parameters: ["inputAngle": Double.pi]),
            CIFilter(name: "CISRGBToneCurveToLinear"),
        ].compactMap { $0 }
    }

    func annotation(at event: NSEvent) -> PDFAnnotation? {
        let place = convert(event.locationInWindow, from: nil)
        guard let page = page(for: place, nearest: false) else { return nil }
        let point = convert(place, to: page)
        return page.annotations.last { $0.isMarkup && $0.covers(point) }
    }

    override func mouseDown(with event: NSEvent) {
        session.select(nil)
        press = event.locationInWindow
        super.mouseDown(with: event)
        // 点击后焦点会落到内部的页面视图，Esc 和删除键就收不到了
        window?.makeFirstResponder(self)
        // PDFView 可能在上面一直跟到松手，也可能稍后另外送来 mouseUp，两种都要处理，但只处理一次
        if let up = NSApp.currentEvent, up.type == .leftMouseUp { settle(up) }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        settle(event)
    }

    /// 拖选结束后按当前工具标注；没有选中文字就是点击，点在批注上则打开它
    private func settle(_ event: NSEvent) {
        guard let start = press else { return }
        press = nil
        let end = event.locationInWindow
        if let selection = currentSelection, selection.string?.isEmpty == false {
            if let tool = session.tool, tool != .note { session.mark(selection, tool) }
        } else if session.canEdit, hypot(end.x - start.x, end.y - start.y) < 4, let annotation = annotation(at: event) {
            session.select(annotation)
            session.canvas?.editNote()
        }
    }

    override func keyDown(with event: NSEvent) {
        let selected = session.selected
        switch event.keyCode {
        case 51, 117: if let selected { session.remove(selected) } else { super.keyDown(with: event) }
        case 53:
            session.tool = nil
            session.select(nil)
        case 123...126 where selected?.isStamp == true:
            guard let selected, let page = selected.page, session.canEdit else { return }
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
            let delta = [123: CGPoint(x: -step, y: 0), 124: CGPoint(x: step, y: 0), 125: CGPoint(x: 0, y: -step), 126: CGPoint(x: 0, y: step)][event.keyCode]!
            // 按读者看到的方向移动，页面可能带旋转
            let turned = delta.applying(CGAffineTransform(rotationAngle: CGFloat(page.rotation) * .pi / 180))
            session.move(selected, from: selected.bounds, to: PDFGeometry.moved(selected.bounds, by: turned, within: page.bounds(for: .cropBox)))
        default: super.keyDown(with: event)
        }
    }

    @objc func undo(_ sender: Any?) { session.undo() }
    @objc func redo(_ sender: Any?) { session.redo() }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        if let annotation = annotation(at: event), session.canEdit {
            session.select(annotation)
            menu.addItem(ActionItem("编辑批注…") { [session] in session.canvas?.editNote() })
            menu.addItem(ActionItem("删除批注") { [session] in session.remove(annotation) })
            return menu
        }
        guard currentSelection?.string?.isEmpty == false else { return nil }
        menu.addItem(withTitle: "拷贝", action: #selector(copy(_:)), keyEquivalent: "").target = self
        if session.canEdit {
            menu.addItem(.separator())
            for markup in [PDFMarkup.highlight, .underline, .strikeOut] {
                menu.addItem(ActionItem(markup.title) { [session] in session.canvas?.selection.map { _ = session.mark($0, markup) } })
            }
        }
        return menu
    }
}

/// 用闭包响应的菜单项
final class ActionItem: NSMenuItem {
    private let body: () -> Void
    init(_ title: String, _ body: @escaping () -> Void) {
        self.body = body
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) 未使用") }
    @objc private func run() { body() }
}

/// 画选中框，处理签名的拖动和缩放，以及放置文字批注
final class PDFOverlay: NSView {
    private let session: PDFSession
    private unowned let pdf: PDFTextView
    private enum Drag { case move(CGPoint), resize(x: Bool, y: Bool) }
    private var drag: (kind: Drag, start: CGRect)?

    init(_ session: PDFSession, _ pdf: PDFTextView) {
        (self.session, self.pdf) = (session, pdf)
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    private func stamp(at place: CGPoint) -> PDFAnnotation? {
        guard session.canEdit, let page = pdf.page(for: place, nearest: false) else { return nil }
        let point = pdf.convert(place, to: page)
        return page.annotations.last { $0.isStamp && $0.bounds.contains(point) }
    }

    private var frameOfSelected: CGRect? {
        guard let selected = session.selected, let page = selected.page else { return nil }
        return pdf.convert(selected.bounds, from: page)
    }

    /// 四角的缩放点，x、y 为 true 表示画面上的右侧、上侧
    private func corner(at place: CGPoint) -> (x: Bool, y: Bool)? {
        guard session.canEdit, session.selected?.isStamp == true, let frame = frameOfSelected else { return nil }
        for x in [false, true] {
            for y in [false, true] where hypot(place.x - (x ? frame.maxX : frame.minX), place.y - (y ? frame.maxY : frame.minY)) < 9 { return (x, y) }
        }
        return nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview, frame.contains(point) else { return nil }
        let place = convert(point, from: superview)
        return session.tool == .note || corner(at: place) != nil || stamp(at: place) != nil ? self : nil
    }

    override func scrollWheel(with event: NSEvent) { pdf.documentView?.enclosingScrollView?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { pdf.magnify(with: event) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(pdf)
        let place = convert(event.locationInWindow, from: nil)
        if session.tool == .note {
            if let page = pdf.page(for: place, nearest: true) { session.addNote(at: pdf.convert(place, to: page), on: page) }
            return
        }
        if corner(at: place) != nil, let selected = session.selected, let page = selected.page {
            // 页面可能带旋转，换算成页面坐标后再判断是哪个角
            let point = pdf.convert(place, to: page)
            drag = (.resize(x: point.x > selected.bounds.midX, y: point.y > selected.bounds.midY), selected.bounds)
        } else if let hit = stamp(at: place), let page = hit.page {
            session.select(hit)
            drag = (.move(pdf.convert(place, to: page)), hit.bounds)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let selected = session.selected, let page = selected.page else { return }
        let point = pdf.convert(convert(event.locationInWindow, from: nil), to: page), limit = page.bounds(for: .cropBox)
        switch drag.kind {
        case .move(let from): selected.bounds = PDFGeometry.moved(drag.start, by: CGPoint(x: point.x - from.x, y: point.y - from.y), within: limit)
        case .resize(let x, let y): selected.bounds = PDFGeometry.resized(drag.start, corner: (x, y), to: point, within: limit)
        }
        pdf.annotationsChanged(on: page)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) { endDrag() }

    /// 拖到哪里算哪里。保存前也要调用，否则保存期间才松手的话，这一步没写进文件却会标成已保存
    func endDrag() {
        guard let drag else { return }
        self.drag = nil
        if let selected = session.selected { session.move(selected, from: drag.start, to: selected.bounds) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let hit = stamp(at: convert(event.locationInWindow, from: nil)) else { return nil }
        session.select(hit)
        let menu = NSMenu()
        menu.addItem(ActionItem("删除签名") { [session] in session.remove(hit) })
        return menu
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let place = convert(event.locationInWindow, from: nil)
        if session.tool == .note { NSCursor.crosshair.set() } else if let corner = corner(at: place) {
            if #available(macOS 15, *) {
                NSCursor.frameResize(position: corner.x == corner.y ? (corner.x ? .topRight : .bottomLeft) : (corner.x ? .bottomRight : .topLeft), directions: .all).set()
            } else { NSCursor.crosshair.set() }
        } else if stamp(at: place) != nil { (drag == nil ? NSCursor.openHand : .closedHand).set() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let selected = session.selected, let frame = frameOfSelected else { return }
        NSColor.controlAccentColor.setStroke()
        let outline = NSBezierPath(rect: frame.insetBy(dx: -1, dy: -1))
        outline.lineWidth = 1.5
        outline.stroke()
        guard selected.isStamp else { return }
        for x in [frame.minX - 1, frame.maxX + 1] {
            for y in [frame.minY - 1, frame.maxY + 1] {
                let handle = NSBezierPath(ovalIn: CGRect(x: x - 4.5, y: y - 4.5, width: 9, height: 9))
                NSColor.white.setFill()
                handle.fill()
                handle.lineWidth = 1.5
                handle.stroke()
            }
        }
    }
}

@MainActor
final class PDFNoteDraft: ObservableObject {
    let annotation: PDFAnnotation
    @Published var text: String
    init(_ annotation: PDFAnnotation) {
        self.annotation = annotation
        text = annotation.contents ?? ""
    }
}

/// 批注的文字、颜色和删除
struct PDFNoteEditor: View {
    @ObservedObject var session: PDFSession
    @ObservedObject var draft: PDFNoteDraft
    @FocusState private var focused: Bool
    private var annotation: PDFAnnotation { draft.annotation }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextEditor(text: $draft.text)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty { Text("写点说明").font(.system(size: 13)).foregroundStyle(.tertiary).padding(.leading, 11).padding(.top, 6).allowsHitTesting(false) }
                }
                .frame(height: 90)
                .focused($focused)
            HStack(spacing: 8) {
                ForEach(PDFMarkup.colors, id: \.self) { color in
                    let chosen = annotation.color.isClose(to: color)
                    Button { session.setColor(color, of: annotation) } label: {
                        Circle().fill(Color(nsColor: color)).frame(width: 16, height: 16)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(chosen ? 0.7 : 0.15), lineWidth: chosen ? 2 : 1))
                    }
                    .buttonStyle(.plain).pointingHandCursor()
                    .accessibilityLabel("颜色")
                }
                Spacer()
                ViewerTool("trash", "删除批注") { session.remove(annotation) }
            }
        }
        .frame(width: 242)
        .padding(12)
        .onAppear { focused = annotation.isNote }
    }
}

private extension NSColor {
    func isClose(to other: NSColor) -> Bool {
        guard let a = usingColorSpace(.sRGB), let b = other.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) < 0.06
    }
}
