import AppKit
import SwiftUI

/// 与 LazyVStack 使用同一套行高。文件夹占一行，搜索命中行指向所属文件。
struct FolderMarquee {
    static let rowHeight: CGFloat = 24
    static let spacing: CGFloat = 1
    static let inset: CGFloat = 6

    let rows: [URL?]
    let start: CGPoint
    let original: FolderSelection
    let modifiers: NSEvent.ModifierFlags

    func range(to end: CGPoint, width: CGFloat) -> Range<Int> {
        let x = min(start.x, end.x)...max(start.x, end.x)
        guard x.upperBound >= Self.inset, x.lowerBound <= width - Self.inset else { return 0..<0 }
        let stride = Self.rowHeight + Self.spacing
        let top = min(start.y, end.y), bottom = max(start.y, end.y)
        let first = min(rows.count, max(0, Int(floor((top + Self.spacing) / stride))))
        let last = min(rows.count, Int(floor(bottom / stride)) + 1)
        return first..<max(first, last)
    }

    /// 每次都从按下鼠标时的选择计算，缩小选框或反向拖动不会留下旧的勾选。
    func selection(in range: Range<Int>) -> FolderSelection {
        var seen = Set<URL>()
        let files = rows[range].compactMap { $0 }.filter { seen.insert($0).inserted }
        var result = original
        if modifiers.contains(.command) {
            result.toggleGroup(files)
        } else if modifiers.contains(.shift) {
            result.addGroup(files)
        } else {
            result.selectAll(files)
        }
        return result
    }
}

/// 手势在可见区域中，起点和命中范围在列表内容中。滚动时只移动选框的可见部分。
@MainActor @Observable
final class FolderDrag {
    private(set) var frame: CGRect?
    // 拖动时只更新行高亮，松手再提交。底部工具栏增高会改变列表的可视范围。
    private(set) var preview: FolderSelection?
    weak var document: NSView?
    private var drag: FolderMarquee?
    private var lastRange: Range<Int>?
    private var point = CGPoint.zero
    private var timer: Timer?
    private var escape: Any?
    private var cancelled = false

    func move(from start: CGPoint, to point: CGPoint, rows: @autoclosure () -> [URL?], selection: FolderSelection) {
        guard !cancelled, let document else { return }
        if drag == nil {
            let origin = CGPoint(x: start.x, y: start.y + document.visibleRect.minY)
            drag = FolderMarquee(rows: rows(), start: origin, original: selection, modifiers: NSEvent.modifierFlags)
            escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let handled = MainActor.assumeIsolated {
                    guard let self, event.keyCode == 53, event.window === self.document?.window else { return false }
                    self.cancel()
                    return true
                }
                return handled ? nil : event
            }
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.scroll() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        self.point = point
        update()
    }

    private func update() {
        guard let drag, let document else { return }
        let visible = document.visibleRect
        let end = CGPoint(x: point.x, y: visible.minY + min(max(0, point.y), visible.height))
        let from = min(max(drag.start.y, visible.minY), visible.maxY)
        let x = min(max(0, point.x), visible.width)
        let rect = CGRect(x: min(drag.start.x, x), y: min(from, end.y) - visible.minY,
                          width: max(1, abs(x - drag.start.x)), height: max(1, abs(end.y - from)))
        if frame != rect { frame = rect }
        let range = drag.range(to: end, width: document.bounds.width)
        guard range != lastRange else { return }
        lastRange = range
        preview = drag.selection(in: range)
    }

    private func scroll() {
        guard let document, let scroll = document.enclosingScrollView else { return }
        let clip = scroll.contentView
        let edge = min(24, clip.bounds.height / 4)
        let delta = min(0, point.y - edge) + max(0, point.y - (clip.bounds.height - edge))
        if delta != 0 {
            let next = clip.bounds.offsetBy(dx: 0, dy: min(24, max(-24, delta)))
            let origin = clip.constrainBoundsRect(next).origin
            if origin != clip.bounds.origin {
                clip.scroll(to: origin)
                scroll.reflectScrolledClipView(clip)
            }
        }
        update()
    }

    func cancel() {
        guard drag != nil else { return }
        finish()
        cancelled = true
    }

    func finish() {
        timer?.invalidate()
        timer = nil
        if let escape { NSEvent.removeMonitor(escape) }
        escape = nil
        drag = nil
        preview = nil
        lastRange = nil
        cancelled = false
        if frame != nil { frame = nil }
    }
}

struct FolderDragDocument: NSViewRepresentable {
    let drag: FolderDrag
    final class Document: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Document {
        let view = Document()
        drag.document = view
        return view
    }
    func updateNSView(_ view: Document, context: Context) { drag.document = view }
}

private struct FolderDragOverlay: View {
    let drag: FolderDrag
    var body: some View {
        if let rect = drag.frame {
            Rectangle().fill(Color.accentColor.opacity(0.12))
                .overlay { Rectangle().strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 1) }
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct FolderDragList<Content: View>: View {
    let drag: FolderDrag
    @Binding var selection: FolderSelection
    let enabled: Bool
    let rows: () -> [URL?]
    @ViewBuilder let content: () -> Content
    @GestureState private var dragging = false

    var body: some View {
        GeometryReader { size in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: FolderMarquee.spacing) {
                    content()
                }
                .padding(.horizontal, FolderMarquee.inset)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, minHeight: size.size.height, alignment: .topLeading)
                .background(FolderDragDocument(drag: drag))
            }
            .contentShape(Rectangle())
            .highPriorityGesture(DragGesture(minimumDistance: 4)
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    guard enabled else { return }
                    drag.move(from: value.startLocation, to: value.location, rows: rows(), selection: selection)
                }
                .onEnded { value in
                    defer { drag.finish() }
                    guard enabled, drag.preview != nil else { return }
                    drag.move(from: value.startLocation, to: value.location, rows: rows(), selection: selection)
                    if let preview = drag.preview { selection = preview }
                })
            .overlay(alignment: .topLeading) { FolderDragOverlay(drag: drag) }
            .clipped()
            .onChange(of: dragging) { if !dragging { drag.finish() } }
            .onDisappear { drag.finish() }
        }
    }
}
