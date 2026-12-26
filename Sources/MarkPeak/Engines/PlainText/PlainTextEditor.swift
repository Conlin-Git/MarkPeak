import AppKit
import SwiftUI

/// 带行号的文本视图
final class PlainTextEditor: NSTextView, NSTextStorageDelegate {
    private var matches: [NSRange] = []
    /// 正文用的字体。以汉字开头的文件里 font 返回的是系统替换上的汉字字体，不能用来判断要不要重设
    var codeFont: NSFont? {
        didSet { if codeFont != oldValue { font = codeFont } }
    }
    /// 接在汉字后面输入时，系统会沿用替换上的汉字字体。新写入的文字一律先用正文字体，缺的字再由系统替换
    func textStorage(_ storage: NSTextStorage, willProcessEditing mask: NSTextStorageEditActions, range: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), range.length > 0, let codeFont else { return }
        storage.addAttribute(.font, value: codeFont, range: range)
    }

    static func make() -> (NSScrollView, PlainTextEditor) {
        let storage = NSTextStorage(), layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 8
        layout.addTextContainer(container)
        let view = PlainTextEditor(frame: .zero, textContainer: container)
        storage.delegate = view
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
        text.eachBlock(upTo: text.length) { offset, block in
            for (index, unit) in block.enumerated() where unit == 10 { starts.append(offset + index + 1) }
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
        context.coordinator.synced = Coordinator.contiguous(text)
        view.delegate = context.coordinator
        context.coordinator.view = view
        session.textView = view
        apply(view)
        context.coordinator.recolor(now: true)
        context.coordinator.syncStatus()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = context.coordinator.view else { return }
        apply(view)
        guard !view.hasMarkedText(), !Coordinator.same(context.coordinator.synced, text) else { return }
        // 磁盘上的文件被改写或还原到旧版本
        context.coordinator.reloading = true
        defer { context.coordinator.reloading = false }
        session.invalidateFind()
        let selection = view.selectedRange()
        view.string = text
        context.coordinator.synced = Coordinator.contiguous(text)
        view.setSelectedRange(NSRange(location: min(selection.location, (text as NSString).length), length: 0))
        context.coordinator.undo.removeAllActions()
        context.coordinator.recolor(now: true)
        context.coordinator.syncStatus()
        (scroll.verticalRulerView as? LineNumbers)?.changed()
    }

    private func apply(_ view: PlainTextEditor) {
        let family = settings.style.codeFont
        let size = 13 * session.zoom
        let font = (family.isEmpty ? nil : NSFont(name: family, size: size)) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        view.codeFont = font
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
        var reloading = false

        /// 等 SwiftUI 完成本轮更新，再根据当时的文稿和光标重算状态。
        func syncStatus() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let view, parent.session.textView === view else { return }
                let session = parent.session
                session.moved(to: view.selectedRange().location, in: view.string as NSString)
                session.validate(synced)
                if session.search.visible { session.find(from: view.selectedRange().location) }
            }
        }
        /// 视图里现在的文字。视图给出的字符串逐字节读取很慢，转成连续存放后留一份，比较和 JSON 解析都快几十倍
        var synced = ""

        static func contiguous(_ text: String) -> String {
            guard !text.isContiguousUTF8 else { return text }
            // makeContiguousUTF8 逐字取，2 MB 要 30 毫秒，让 Foundation 整块转
            let source = text as NSString, room = source.maximumLengthOfBytes(using: String.Encoding.utf8.rawValue)
            var left = NSRange()
            let quick = String(unsafeUninitializedCapacity: room) { buffer in
                var used = 0
                source.getBytes(buffer.baseAddress, maxLength: room, usedLength: &used, encoding: String.Encoding.utf8.rawValue, range: NSRange(location: 0, length: source.length), remaining: &left)
                return used
            }
            if left.length == 0 { return quick }
            // 含有不成对的代理字符，整块转不了
            var slow = text
            slow.makeContiguousUTF8()
            return slow
        }
        static func same(_ first: String, _ second: String) -> Bool {
            let quick = first.utf8.withContiguousStorageIfAvailable { left in
                second.utf8.withContiguousStorageIfAvailable { right in left.count == right.count && (left.isEmpty || memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0) }
            }
            return (quick ?? nil) ?? first.utf8.elementsEqual(second.utf8)
        }

        init(_ parent: PlainTextCanvas) { self.parent = parent }
        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let view, !view.hasMarkedText() else { return }
            synced = Self.contiguous(view.string)
            parent.text = synced
            recolor(now: false)
            parent.session.validate(synced)
            if parent.session.search.visible { parent.session.find(from: view.selectedRange().location) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !reloading, let view else { return }
            parent.session.moved(to: view.selectedRange().location, in: view.string as NSString)
        }

        func recolor(now: Bool) {
            coloring?.cancel()
            guard let view, let language = parent.session.language, (view.textStorage?.length ?? 0) <= SyntaxHighlighter.limit else { return }
            let text = synced
            coloring = Task { [weak self] in
                if !now { try? await Task.sleep(for: .milliseconds(180)) }
                guard !Task.isCancelled else { return }
                let spans = await SyntaxHighlighter.shared.spans(text, language: language)
                guard !Task.isCancelled, let self, let view = self.view, !view.hasMarkedText(), Self.same(synced, text), let layout = view.layoutManager else { return }
                let length = view.textStorage?.length ?? 0
                layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
                for span in spans where NSMaxRange(span.range) <= length { if let color = SyntaxHighlighter.color(span.scope) { layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: span.range) } }
            }
        }
    }
}
