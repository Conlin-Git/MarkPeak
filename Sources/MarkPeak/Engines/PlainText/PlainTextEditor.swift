import AppKit
import SwiftUI

/// 带行号的文本视图
final class PlainTextEditor: NSTextView {
    private var matches: [NSRange] = []

    static func make() -> (NSScrollView, PlainTextEditor) {
        let storage = NSTextStorage(), layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 8
        layout.addTextContainer(container)
        let view = PlainTextEditor(frame: .zero, textContainer: container)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = NSSize(width: 4, height: 10)
        let scroll = PlainTextScroll()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = view
        scroll.verticalRulerView = LineNumbers(view)
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        return (scroll, view)
    }

    func setWraps(_ wraps: Bool) {
        guard let container = textContainer, let scroll = enclosingScrollView else { return }
        guard container.widthTracksTextView != wraps || scroll.hasHorizontalScroller == wraps else { return }
        isHorizontallyResizable = !wraps
        container.widthTracksTextView = wraps
        container.size = NSSize(width: wraps ? scroll.contentSize.width : CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.hasHorizontalScroller = !wraps
        scroll.tile()
        needsDisplay = true
    }

    /// 整篇替换，可以撤销
    func replaceAll(with text: String) {
        let range = NSRange(location: 0, length: (string as NSString).length)
        guard shouldChangeText(in: range, replacementString: text) else { return }
        textStorage?.replaceCharacters(in: range, with: text)
        didChangeText()
    }

    func showMatches(_ ranges: [NSRange], current: NSRange?) {
        guard let layoutManager else { return }
        let length = (string as NSString).length
        for range in matches where NSMaxRange(range) <= length { layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: range) }
        matches = ranges
        for range in ranges { layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.32), forCharacterRange: range) }
        if let current { layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.systemOrange.withAlphaComponent(0.75), forCharacterRange: current) }
    }

    /// 拖进来的文件交给窗口处理，不把路径当文字插入
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes.filter { $0 != .fileURL && $0.rawValue != "NSFilenamesPboardType" } }

    /// 回车时沿用上一行的缩进
    override func insertNewline(_ sender: Any?) {
        let text = string as NSString
        let line = text.substring(with: text.lineRange(for: NSRange(location: selectedRange().location, length: 0)))
        let column = selectedRange().location - text.lineRange(for: NSRange(location: selectedRange().location, length: 0)).location
        let indent = String(line.prefix { $0 == " " || $0 == "\t" }.prefix(column))
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }
}

/// 行号栏变宽后，折行的正文要跟着变窄，否则行首会被盖住
private final class PlainTextScroll: NSScrollView {
    override func tile() {
        super.tile()
        guard let text = documentView as? NSTextView, text.textContainer?.widthTracksTextView == true else { return }
        // 新系统里行号栏浮在内容上方，用左侧内边距让出位置
        let insets = contentView.contentInsets
        let width = contentView.frame.width - insets.left - insets.right
        if abs(text.frame.width - width) > 0.5 { text.setFrameSize(NSSize(width: width, height: text.frame.height)) }
        if contentView.bounds.minX != -insets.left { contentView.setBoundsOrigin(NSPoint(x: -insets.left, y: contentView.bounds.minY)) }
    }
}

private final class LineNumbers: NSRulerView {
    private weak var editor: PlainTextEditor?
    private var starts: [Int] = [0]
    private var stale = true

    init(_ view: PlainTextEditor) {
        editor = view
        super.init(scrollView: nil, orientation: .verticalRuler)
        clientView = view
        ruleThickness = 40
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: NSText.didChangeNotification, object: view)
        NotificationCenter.default.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: view)
    }
    required init(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    @objc func changed() { stale = true; needsDisplay = true }

    private func rebuild(_ text: NSString) {
        stale = false
        starts = [0]
        var location = 0
        while location < text.length {
            let range = text.range(of: "\n", range: NSRange(location: location, length: text.length - location))
            guard range.location != NSNotFound else { break }
            location = NSMaxRange(range)
            starts.append(location)
        }
        let digits = max(2, String(starts.count).count)
        let width = ceil(CGFloat(digits) * 7.5 + 18)
        if abs(ruleThickness - width) > 0.5 { ruleThickness = width }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let editor, let layout = editor.layoutManager, let container = editor.textContainer else { return }
        let text = editor.string as NSString
        if stale { rebuild(text) }
        editor.backgroundColor.setFill()
        bounds.fill()
        let visible = editor.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var low = 0, high = starts.count
        while low < high { let middle = (low + high) / 2; if starts[middle] <= characters.location { low = middle + 1 } else { high = middle } }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor]
        let offset = convert(NSPoint.zero, from: editor).y + editor.textContainerOrigin.y
        for index in max(0, low - 1)..<starts.count {
            guard starts[index] <= NSMaxRange(characters) else { break }
            let frame: NSRect
            if starts[index] >= text.length {
                frame = layout.extraLineFragmentRect
                if frame.isEmpty, text.length > 0 { break }
            } else {
                frame = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: starts[index]), effectiveRange: nil)
            }
            let label = "\(index + 1)" as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: frame.minY + offset + (frame.height - size.height) / 2), withAttributes: attributes)
        }
    }
}

struct PlainTextCanvas: NSViewRepresentable {
    @Binding var text: String
    @ObservedObject var session: PlainTextSession
    @ObservedObject private var settings = ReadingSettings.shared
    var editable = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let (scroll, view) = PlainTextEditor.make()
        view.string = text
        view.delegate = context.coordinator
        context.coordinator.view = view
        session.textView = view
        apply(view)
        context.coordinator.recolor(now: true)
        session.validate(text)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = context.coordinator.view else { return }
        apply(view)
        guard !view.hasMarkedText(), !view.string.utf8.elementsEqual(text.utf8) else { return }
        // 磁盘上的文件被改写或还原到旧版本
        let selection = view.selectedRange()
        view.string = text
        view.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
        context.coordinator.undo.removeAllActions()
        context.coordinator.recolor(now: true)
        session.validate(text)
        (scroll.verticalRulerView as? LineNumbers)?.changed()
    }

    private func apply(_ view: PlainTextEditor) {
        let family = settings.style.codeFont
        let size = 13 * session.zoom
        let font = (family.isEmpty ? nil : NSFont(name: family, size: size)) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        if view.font != font { view.font = font }
        view.isEditable = editable
        view.backgroundColor = .markpeakPaper
        view.enclosingScrollView?.backgroundColor = .markpeakPaper
        view.setWraps(session.wraps)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PlainTextCanvas
        weak var view: PlainTextEditor?
        /// 与文稿的撤销记录分开，外部改动后清空
        let undo = UndoManager()
        private var coloring: Task<Void, Never>?

        init(_ parent: PlainTextCanvas) { self.parent = parent }
        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let view, !view.hasMarkedText() else { return }
            parent.text = view.string
            recolor(now: false)
            parent.session.validate(view.string)
            if parent.session.search.visible { parent.session.find(from: view.selectedRange().location) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view else { return }
            parent.session.moved(to: view.selectedRange().location, in: view.string as NSString)
        }

        func recolor(now: Bool) {
            coloring?.cancel()
            guard let view, let language = parent.session.language, view.string.utf16.count <= SyntaxHighlighter.limit else { return }
            let text = view.string
            coloring = Task { [weak self] in
                if !now { try? await Task.sleep(for: .milliseconds(180)) }
                guard !Task.isCancelled else { return }
                let spans = await SyntaxHighlighter.shared.spans(text, language: language)
                guard !Task.isCancelled, let view = self?.view, view.string.utf8.elementsEqual(text.utf8), let layout = view.layoutManager else { return }
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: (text as NSString).length))
                for span in spans { if let color = SyntaxHighlighter.color(span.scope) { layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span.range) } }
            }
        }
    }
}
