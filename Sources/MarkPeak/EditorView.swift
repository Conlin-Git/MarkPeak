import AppKit
import MarkPeakStyle
import SwiftUI

/// Markdown 源码编辑器：等宽字体、居中正文栏、轻量语法着色，滚动时同步预览。
struct EditorView: NSViewRepresentable {
    @Binding var text: String
    let session: DocumentSession
    var version: UInt64 = 0
    var liveVersion: (() -> UInt64)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layout.addTextContainer(container)

        let textView = MarkPeakTextView(frame: .zero, textContainer: container)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = .markpeakEditorBackground
        textView.insertionPointColor = MarkdownHighlighter.accent
        textView.selectedTextAttributes = [.backgroundColor: NSColor.dynamic(light: 0xDCDDF7, dark: 0x34366A)]
        textView.delegate = context.coordinator

        let scroll = SourceScrollView()
        scroll.verticalScroller = SourceScroller()
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScroller?.controlSize = .mini
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .markpeakEditorBackground
        scroll.documentView = textView
        scroll.contentView.postsBoundsChangedNotifications = true

        let coordinator = context.coordinator
        coordinator.textView = textView
        coordinator.lastSyncedVersion = version
        coordinator.fontSize = Self.fontSize(session)
        coordinator.style = ReadingSettings.shared.style
        textView.string = text
        textView.sourceIndex.rebuild(storage.string as NSString)
        storage.delegate = coordinator
        coordinator.restyle()
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.boundsDidChange),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        session.editor = textView
        textView.session = session
        textView.registerForDraggedTypes(textView.registeredDraggedTypes + [.fileURL])
        session.confirmPatch = { [weak coordinator] version in
            guard let coordinator, coordinator.patched else { return }
            coordinator.patched = false
            coordinator.lastSyncedVersion = version
        }
        session.editorScrollSync = { [weak coordinator] in coordinator?.syncPreview() }
        session.editorScrollToLine = { [weak coordinator] line in coordinator?.scroll(toLine: line) }
        session.applySourcePatch = { [weak coordinator] oldText, range, replacement in
            guard let coordinator, let view = coordinator.textView, coordinator.parent.session.sourceVisible,
                  !view.hasMarkedText(), coordinator.lastSyncedVersion == coordinator.parent.session.sourceVersion,
                  coordinator.parent.liveVersion?() == coordinator.lastSyncedVersion else { return }
            coordinator.replaceExternal(range, with: replacement)
            coordinator.patched = true
        }
        DispatchQueue.main.async { [weak session] in session?.sourceEditorDidAppear() }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard session.sourceVisible else {
            coordinator.wasVisible = false
            return
        }
        guard let textView = coordinator.textView, !textView.hasMarkedText() else { return }
        if !coordinator.wasVisible {
            coordinator.wasVisible = true
            DispatchQueue.main.async { [weak session] in session?.sourceEditorDidAppear() }
        }
        let size = Self.fontSize(session)
        var needsRestyle = false
        textView.updateBottomSpace()
        coordinator.updateFocus()
        if coordinator.style != ReadingSettings.shared.style {
            coordinator.style = ReadingSettings.shared.style
            scroll.backgroundColor = .markpeakEditorBackground
            textView.backgroundColor = .markpeakEditorBackground
            textView.setFrameSize(textView.frame.size)
            needsRestyle = true
        }
        if coordinator.fontSize != size {
            coordinator.fontSize = size
            needsRestyle = true
        }
        // 外部改动（分栏右侧的可视化编辑、撤销到文件、外部编辑器修改后重新载入）
        if coordinator.lastSyncedVersion != version {
            coordinator.applyExternal(text)
            coordinator.lastSyncedVersion = version
        }
        if needsRestyle { coordinator.restyle() }
    }

    /// 源码字号跟随正文字号等比变化，默认 14
    static func fontSize(_ session: DocumentSession) -> CGFloat { 14 * session.zoom * ReadingSettings.shared.style.fontSize / 16 }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate, @preconcurrency NSTextStorageDelegate {
        var lastSyncedVersion: UInt64 = 0
        var patched = false
        var parent: EditorView
        weak var textView: MarkPeakTextView?
        var fontSize: CGFloat = 14
        var style = ReadingStyle()
        private var dimmed = false
        var wasVisible = true
        private var pendingStyle: NSRange?
        private var syncScheduled = false
        /// 程序改动文字 / 滚动时不反向同步预览，避免打断右侧的编辑
        private var suppressSync = false
        /// 源码自己的撤销记录：与右侧可视化编辑（WebKit）分开，外部改动后清空，避免撤销到错位的位置
        private let undo = UndoManager()

        init(_ parent: EditorView) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textViewDidChangeSelection(_ notification: Notification) {
            parent.session.sourceSelectionDidChange()
            updateFocus()
            if NSApp.currentEvent?.type == .keyDown { textView?.centerCaret() }
        }

        /// 专注模式：淡化可见范围内当前段落以外的文字。用临时属性，不影响语法着色和撤销
        func updateFocus() {
            guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
            let length = textView.textStorage?.length ?? 0
            if dimmed { layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length)) }
            dimmed = ReadingSettings.shared.focusMode && length > 0
            guard dimmed else { return }
            let current = (textView.string as NSString).paragraphRange(for: textView.selectedRange())
            let origin = textView.textContainerOrigin
            let glyphs = layout.glyphRange(forBoundingRect: textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
            let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let color = MarkdownHighlighter.muted.withAlphaComponent(0.45)
            for range in [NSRange(location: visible.location, length: max(0, min(current.location, NSMaxRange(visible)) - visible.location)),
                          NSRange(location: max(visible.location, NSMaxRange(current)), length: max(0, NSMaxRange(visible) - max(visible.location, NSMaxRange(current))))]
            where range.length > 0 {
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: range)
            }
        }

        /// 只替换变化的部分：保留滚动位置和选区
        func applyExternal(_ text: String) {
            guard let textView else { return }
            let old = textView.string as NSString
            let new = text as NSString
            let common = min(old.length, new.length)
            var prefix = 0
            while prefix < common, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
            var suffix = 0
            while suffix < common - prefix,
                  old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
            // 不同 emoji 可能共享一个 UTF-16 代理项，替换范围必须覆盖完整字符。
            if prefix > 0, prefix < old.length, CFStringIsSurrogateLowCharacter(old.character(at: prefix)) { prefix -= 1 }
            if suffix > 0, suffix < old.length, CFStringIsSurrogateLowCharacter(old.character(at: old.length - suffix)) { suffix -= 1 }
            let replacement = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
            replaceExternal(NSRange(location: prefix, length: old.length - prefix - suffix), with: replacement)
        }

        func replaceExternal(_ range: NSRange, with replacement: String) {
            guard let textView, let storage = textView.textStorage, NSMaxRange(range) <= storage.length else { return }
            let delta = (replacement as NSString).length - range.length
            let selection = textView.selectedRanges.map { $0.rangeValue }
            beginSuppressingSync()
            storage.replaceCharacters(in: range, with: replacement)
            textView.selectedRanges = selection.map { r in
                var loc = r.location
                if loc >= NSMaxRange(range) { loc += delta } else if loc > range.location { loc = range.location }
                loc = min(max(0, loc), storage.length)
                return NSValue(range: NSRange(location: loc, length: min(r.length, storage.length - loc)))
            }
            undo.removeAllActions()
            applyPendingStyles()
            parent.session.editorTextDidChange()
        }

        /// 滚动到源码第 line 行（从 0 开始，可带小数表示行内位置；负数为文档顶部）
        func scroll(toLine line: Double) {
            guard let textView, let layout = textView.layoutManager, let container = textView.textContainer,
                  let scroll = textView.enclosingScrollView else { return }
            let starts = textView.sourceIndex.starts
            func top(_ line: Int) -> CGFloat {
                let index = starts[min(max(0, line), starts.count - 1)]
                let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: index, length: 0), actualCharacterRange: nil)
                return layout.boundingRect(forGlyphRange: NSRange(location: glyphs.location, length: 0), in: container).minY
            }
            let maxY = max(0, textView.bounds.height - scroll.contentView.bounds.height)
            var y: CGFloat = 0
            if line >= 0 {
                let base = Int(line)
                var lineTop = top(base)
                if base + 1 < starts.count { lineTop += (top(base + 1) - lineTop) * CGFloat(line - Double(base)) }
                y = min(maxY, max(0, lineTop + textView.textContainerOrigin.y - 28))
            }
            beginSuppressingSync()
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
        }

        private func beginSuppressingSync() {
            suppressSync = true
            DispatchQueue.main.async { [weak self] in
                DispatchQueue.main.async { self?.suppressSync = false }
            }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            parent.text = textView.string
            patched = false
            lastSyncedVersion = parent.liveVersion?() ?? parent.version
            // 输入法组字过程中不改属性，否则会打断中文输入
            if !textView.hasMarkedText() {
                applyPendingStyles()
                parent.session.editorTextDidChange()
                updateFocus()
            }
            textView.centerCaret()
        }

        func textStorage(_ storage: NSTextStorage, didProcessEditing actions: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard actions.contains(.editedCharacters), let textView else { return }
            // IME 可能在 didChangeText 前多次编辑，此时先前的待着色范围也会移动。
            let dirty = textView.sourceIndex.update(storage.string as NSString, editedRange: editedRange, delta: delta)
            if let pending = pendingStyle {
                let start = min(pending.location, editedRange.location)
                let end = min(storage.length, max(NSMaxRange(editedRange), NSMaxRange(pending) + max(0, delta)))
                pendingStyle = NSUnionRange(dirty, NSRange(location: start, length: max(0, end - start)))
            } else {
                pendingStyle = dirty
            }
        }

        private func applyPendingStyles() {
            guard let dirty = pendingStyle else { return }
            restyle(range: dirty)
        }

        func restyle(range: NSRange? = nil) {
            guard let textView, let storage = textView.textStorage else { return }
            pendingStyle = nil
            MarkdownHighlighter.apply(to: storage, fontSize: fontSize, index: textView.sourceIndex, range: range)
            textView.typingAttributes = MarkdownHighlighter.baseAttributes(fontSize: fontSize)
        }

        @objc func boundsDidChange(_ note: Notification) {
            guard parent.session.sourceVisible, !syncScheduled else { return }
            syncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncScheduled = false
                self.parent.session.updateEditorFindHighlights()
                self.updateFocus()
                if !self.suppressSync { self.syncPreview() }
            }
        }

        func syncPreview() {
            guard parent.session.sourceVisible, !parent.session.aligningEditor, let textView, let layout = textView.layoutManager, let container = textView.textContainer,
                  let scroll = textView.enclosingScrollView else { return }
            let visible = scroll.contentView.bounds
            let atEnd = visible.maxY >= textView.bounds.height - 2 && visible.minY > 0
            var point = visible.origin
            point.x = 0
            point.y = max(0, point.y - textView.textContainerOrigin.y)
            let glyph = layout.glyphIndex(for: point, in: container)
            let index = layout.characterIndexForGlyph(at: glyph)
            parent.session.scrollPreview(toLine: textView.sourceIndex.line(at: index), atEnd: atEnd)
        }
    }
}

/// AppKit 会在视图加入窗口时重新应用系统滚动条偏好。
private final class SourceScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }
}

private final class SourceScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard knob.height > 0 else { return }
        let bar = NSRect(x: bounds.maxX - 6, y: knob.minY, width: 4, height: knob.height)
        NSColor.secondaryLabelColor.withAlphaComponent(0.45).setFill()
        NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
}

/// 正文栏最大宽度 760pt，窗口更宽时左右留白居中
final class MarkPeakTextView: NSTextView {
    let sourceIndex = SourceTextIndex()
    weak var session: DocumentSession?
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        if let session, let urls = board.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: ["public.image"]]) as? [URL],
            let url = urls.first, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
            size <= 25 * 1024 * 1024, let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            let offset = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
            setSelectedRange(NSRange(location: offset, length: 0))
            session.saveImage(data, toSource: true)
            return true
        }
        return super.performDragOperation(sender)
    }
    override func paste(_ sender: Any?) {
        let board = NSPasteboard.general
        if let session, let data = board.data(forType: .png) ?? board.data(forType: .tiff),
           board.string(forType: .string) == nil {
            session.saveImage(data, toSource: true)
        } else { super.paste(sender) }
    }
    override func insertNewline(_ sender: Any?) {
        let range = selectedRange()
        let value = string as NSString
        let line = value.lineRange(for: range)
        let before = value.substring(with: NSRange(location: line.location, length: range.location - line.location))
        guard !hasMarkedText(), range.length == 0,
              let match = before.firstMatch(of: #/^([ \t]*)([-+*]|>|\d+[.)])[ \t]+(\[[ xX]\][ \t]+)?(.*)$/#) else {
            super.insertNewline(sender)
            return
        }
        var contentsEnd = 0
        value.getLineStart(nil, end: nil, contentsEnd: &contentsEnd, for: range)
        if match.4.isEmpty && range.location == contentsEnd {
            insertText("", replacementRange: NSRange(location: line.location, length: range.location - line.location))
            return
        }
        var marker = String(match.2)
        if let number = Int(marker.dropLast()), number < Int.max { marker = "\(number + 1)" + marker.suffix(1) }
        insertText("\n" + String(match.1) + marker + (match.3 == nil ? " " : " [ ] "), replacementRange: range)
    }
    override func insertTab(_ sender: Any?) { indent(false) }
    override func insertBacktab(_ sender: Any?) { indent(true) }
    private func indent(_ remove: Bool) {
        let text = string as NSString
        let selection = selectedRange()
        if !remove && selection.length == 0 {
            // 列表项里按 Tab 缩进整项，与 ⇧Tab 对应；在标记后直接插入空格会变成代码块
            let line = text.lineRange(for: selection)
            let inList = text.substring(with: line).firstMatch(of: #/^[ \t]*(?:[-+*]|\d{1,9}[.)])[ \t]/#) != nil
            guard inList, sourceIndex.fence(at: selection.location, in: text) == nil else {
                insertText("    ", replacementRange: selection)
                return
            }
            insertText("    ", replacementRange: NSRange(location: line.location, length: 0))
            setSelectedRange(NSRange(location: selection.location + 4, length: 0))
            return
        }
        let range = text.lineRange(for: selection)
        let old = text.substring(with: range)
        let result = old.replacingOccurrences(of: remove ? #"(?m)^(?:\t| {1,4})"# : #"(?m)^(?=.)"#,
                                              with: remove ? "" : "    ", options: .regularExpression)
        guard old != result else { return }
        insertText(result, replacementRange: range)
        if selection.length > 0 { setSelectedRange(NSRange(location: range.location, length: (result as NSString).length)) }
    }

    /// 上方留白固定，打字机模式把多出来的高度都放在文末，最后一行也能停在窗口中间
    private var bottomSpace: CGFloat = 36
    override var textContainerOrigin: NSPoint { NSPoint(x: super.textContainerOrigin.x, y: 36) }

    func updateBottomSpace() {
        let height = enclosingScrollView?.contentView.bounds.height ?? 0
        let space = ReadingSettings.shared.typewriterMode ? max(36, (height / 2).rounded()) : 36
        guard bottomSpace != space else { return }
        bottomSpace = space
        textContainerInset = NSSize(width: textContainerInset.width, height: space)
        sizeToFit() // 立即得到新的高度，否则第一次居中会被旧高度挡住
    }

    func centerCaret() {
        guard ReadingSettings.shared.typewriterMode, let layout = layoutManager, let container = textContainer, let scroll = enclosingScrollView else { return }
        updateBottomSpace()
        let range = NSRange(location: selectedRange().location, length: 0)
        layout.ensureLayout(for: container)
        let line = range.location < (textStorage?.length ?? 0) || layout.extraLineFragmentRect.height == 0
            ? layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container) : layout.extraLineFragmentRect
        let visible = scroll.contentView.bounds.height
        let y = min(max(0, bounds.height - visible), max(0, line.midY + textContainerOrigin.y - visible / 2))
        guard abs(scroll.contentView.bounds.minY - y) > 2 else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let horizontal = max(32, (newSize.width - CGFloat(ReadingSettings.shared.style.width) + 20) / 2)
        if textContainerInset.width != horizontal {
            textContainerInset = NSSize(width: horizontal, height: bottomSpace)
        }
        super.setFrameSize(newSize)
    }
}

/// 轻量 Markdown 语法着色（只改颜色和字重，不改字号，保证等宽对齐）
@MainActor
enum MarkdownHighlighter {
    static let text = NSColor.dynamic(light: 0x2A2C33, dark: 0xD4D6DD)
    static let heading = NSColor.dynamic(light: 0x14161C, dark: 0xF3F4F8)
    static let accent = NSColor.dynamic(light: 0x2F7BD6, dark: 0x7CC0F5)
    static let muted = NSColor.dynamic(light: 0x8A8E99, dark: 0x767A8A)
    static let code = NSColor.dynamic(light: 0x9A3B52, dark: 0xF2A7BB)
    static let fence = NSColor.dynamic(light: 0x36597A, dark: 0x9CC3E6)

    private static func rx(_ pattern: String, _ options: NSRegularExpression.Options = [.anchorsMatchLines]) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    private static let headingRx = rx(#"^ {0,3}#{1,6}[ \t].*$"#)
    private static let headingMarkRx = rx(#"^ {0,3}#{1,6}(?=[ \t])"#)
    private static let quoteRx = rx(#"^ {0,3}>.*$"#)
    private static let listRx = rx(#"^[ \t]*(?:[-*+]|\d{1,9}[.)])(?=[ \t])"#)
    private static let taskRx = rx(#"(?<=[-*+] )\[[ xX]\](?=[ \t])"#)
    private static let hrRx = rx(#"^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#)
    private static let boldRx = rx(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#)
    private static let italicRx = rx(#"(?<![*\w])\*(?=[^\s*])([^*\n]+?)(?<=[^\s*])\*(?![*\w])"#)
    private static let strikeRx = rx(#"~~(?=\S)(.+?)(?<=\S)~~"#)
    private static let linkRx = rx(#"!?\[[^\]\n]*\]\([^)\n]*\)|<https?://[^>\s]+>"#)
    private static let inlineCodeRx = rx(#"(`+)(?!`)(.+?)(?<!`)\1(?!`)"#)
    private static var attributes: (CGFloat, String, [NSAttributedString.Key: Any])?

    /// 设置里选了代码字体就用它，没有对应字重时退回常规
    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        let family = ReadingSettings.shared.style.codeFont
        if !family.isEmpty, let font = NSFontManager.shared.font(withFamily: family, traits: weight == .regular ? [] : .boldFontMask, weight: 5, size: size)
            ?? NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) { return font }
        return .monospacedSystemFont(ofSize: size, weight: weight)
    }

    static func baseAttributes(fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        let family = ReadingSettings.shared.style.codeFont
        if let attributes, attributes.0 == fontSize, attributes.1 == family { return attributes.2 }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.32
        paragraph.paragraphSpacing = 2
        let value: [NSAttributedString.Key: Any] = [.font: font(fontSize),
                .foregroundColor: text,
                .paragraphStyle: paragraph]
        attributes = (fontSize, family, value)
        return value
    }

    static func apply(to storage: NSTextStorage, fontSize: CGFloat, index: SourceTextIndex, range requested: NSRange? = nil) {
        let all = NSRange(location: 0, length: storage.length)
        let full = requested.map { NSIntersectionRange($0, all) } ?? all
        guard full.length > 0 else { return }
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.setAttributes(baseAttributes(fontSize: fontSize), range: full)
        guard storage.length <= SourceTextIndex.highlightLimit else { return }

        if index.codeStyles.contains(where: { NSIntersectionRange($0, full) == full }) {
            storage.addAttribute(.foregroundColor, value: fence, range: full)
            return
        }
        let bold = font(fontSize, .bold)
        let semibold = font(fontSize, .semibold)
        let italic = NSFontManager.shared.convert(font(fontSize), toHaveTrait: .italicFontMask)

        let string = (storage.string as NSString).substring(with: full)
        let local = NSRange(location: 0, length: full.length)
        func each(_ regex: NSRegularExpression, _ body: (NSRange) -> Void) {
            regex.enumerateMatches(in: string, range: local) { match, _, _ in
                if let range = match?.range { body(NSRange(location: range.location + full.location, length: range.length)) }
            }
        }

        each(headingRx) { storage.addAttributes([.font: bold, .foregroundColor: heading], range: $0) }
        each(headingMarkRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0) }
        each(quoteRx) { storage.addAttribute(.foregroundColor, value: muted, range: $0) }
        each(listRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0) }
        each(taskRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0) }
        each(hrRx) { storage.addAttribute(.foregroundColor, value: muted, range: $0) }
        each(boldRx) { storage.addAttribute(.font, value: semibold, range: $0) }
        each(italicRx) { storage.addAttribute(.font, value: italic, range: $0) }
        each(strikeRx) {
            storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: muted], range: $0)
        }
        each(linkRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0) }
        each(inlineCodeRx) { storage.addAttribute(.foregroundColor, value: code, range: $0) }
        // 代码块与 front matter 最后处理，覆盖内部的其他着色
        let plain = font(fontSize)
        for range in index.codeStyles {
            if range.location >= NSMaxRange(full) { break }
            let overlap = NSIntersectionRange(range, full)
            guard overlap.length > 0 else { continue }
            storage.addAttributes([.font: plain, .foregroundColor: fence], range: overlap)
            storage.removeAttribute(.strikethroughStyle, range: overlap)
        }
        if let range = index.frontStyle {
            let overlap = NSIntersectionRange(range, full)
            if overlap.length > 0 { storage.addAttributes([.font: plain, .foregroundColor: muted], range: overlap) }
        }
    }
}
