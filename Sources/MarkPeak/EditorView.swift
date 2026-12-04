import AppKit
import SwiftUI

/// Markdown 源码编辑器：等宽字体、居中正文栏、轻量语法着色，滚动时同步预览。
struct EditorView: NSViewRepresentable {
    @Binding var text: String
    @ObservedObject var session: DocumentSession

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
        coordinator.fontSize = 14 * session.zoom
        textView.string = text
        coordinator.restyle()
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.boundsDidChange),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        session.editor = textView
        session.editorScrollSync = { [weak coordinator] in coordinator?.syncPreview() }
        session.editorScrollToLine = { [weak coordinator] line in coordinator?.scroll(toLine: line) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        let size = 14 * session.zoom
        var needsRestyle = false
        if coordinator.fontSize != size {
            coordinator.fontSize = size
            needsRestyle = true
        }
        // 外部改动（分栏右侧的可视化编辑、撤销到文件、外部编辑器修改后重新载入）
        if textView.string != text, !textView.hasMarkedText() {
            coordinator.applyExternal(text)
            needsRestyle = true
        }
        if needsRestyle { coordinator.restyle() }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EditorView
        weak var textView: NSTextView?
        var fontSize: CGFloat = 14
        private var lineStarts: [Int]?
        private var syncScheduled = false
        /// 程序改动文字 / 滚动时不反向同步预览，避免打断右侧的编辑
        private var suppressSync = false
        /// 源码自己的撤销记录：与右侧可视化编辑（WebKit）分开，外部改动后清空，避免撤销到错位的位置
        private let undo = UndoManager()

        init(_ parent: EditorView) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textViewDidChangeSelection(_ notification: Notification) {
            parent.session.sourceSelectionDidChange()
        }

        /// 只替换变化的部分：保留滚动位置和选区
        func applyExternal(_ text: String) {
            guard let textView, let storage = textView.textStorage else { return }
            let old = textView.string as NSString
            let new = text as NSString
            let common = min(old.length, new.length)
            var prefix = 0
            while prefix < common, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
            var suffix = 0
            while suffix < common - prefix,
                  old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
            let range = NSRange(location: prefix, length: old.length - prefix - suffix)
            let replacement = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
            let delta = new.length - old.length
            let selection = textView.selectedRanges.map { $0.rangeValue }
            beginSuppressingSync()
            storage.replaceCharacters(in: range, with: replacement)
            textView.selectedRanges = selection.map { r in
                var loc = r.location
                if loc >= NSMaxRange(range) { loc += delta } else if loc > range.location { loc = range.location }
                loc = min(max(0, loc), new.length)
                return NSValue(range: NSRange(location: loc, length: min(r.length, new.length - loc)))
            }
            lineStarts = nil
            undo.removeAllActions()
        }

        /// 滚动到源码第 line 行（从 0 开始，可带小数表示行内位置；负数为文档顶部）
        func scroll(toLine line: Double) {
            guard let textView, let layout = textView.layoutManager, let container = textView.textContainer,
                  let scroll = textView.enclosingScrollView else { return }
            _ = self.line(at: 0)
            guard let starts = lineStarts else { return }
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
            lineStarts = nil
            parent.text = textView.string
            // 输入法组字过程中不改属性，否则会打断中文输入
            if !textView.hasMarkedText() {
                restyle()
                parent.session.editorTextDidChange()
            }
        }

        func restyle() {
            guard let textView, let storage = textView.textStorage else { return }
            MarkdownHighlighter.apply(to: storage, fontSize: fontSize)
            textView.typingAttributes = MarkdownHighlighter.baseAttributes(fontSize: fontSize)
        }

        @objc func boundsDidChange(_ note: Notification) {
            guard parent.session.sourceVisible, !syncScheduled, !suppressSync else { return }
            syncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncScheduled = false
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
            parent.session.scrollPreview(toLine: line(at: index), atEnd: atEnd)
        }

        private func line(at index: Int) -> Int {
            if lineStarts == nil, let string = textView?.string as NSString? {
                var starts = [0]
                var range = NSRange(location: 0, length: string.length)
                while true {
                    let found = string.range(of: "\n", options: .literal, range: range)
                    if found.location == NSNotFound { break }
                    starts.append(found.location + 1)
                    range = NSRange(location: found.location + 1, length: string.length - found.location - 1)
                }
                lineStarts = starts
            }
            guard let starts = lineStarts else { return 0 }
            var lo = 0, hi = starts.count - 1
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                if starts[mid] <= index { lo = mid } else { hi = mid - 1 }
            }
            return lo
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
    override func setFrameSize(_ newSize: NSSize) {
        let horizontal = max(32, (newSize.width - 760) / 2)
        if textContainerInset.width != horizontal {
            textContainerInset = NSSize(width: horizontal, height: 36)
        }
        super.setFrameSize(newSize)
    }
}

/// 轻量 Markdown 语法着色（只改颜色和字重，不改字号，保证等宽对齐）
enum MarkdownHighlighter {
    static let text = NSColor.dynamic(light: 0x2A2C33, dark: 0xD4D6DD)
    static let heading = NSColor.dynamic(light: 0x14161C, dark: 0xF3F4F8)
    static let accent = NSColor.dynamic(light: 0x2F7BD6, dark: 0x7CC0F5)
    static let muted = NSColor.dynamic(light: 0x8A8E99, dark: 0x767A8A)
    static let code = NSColor.dynamic(light: 0x9A3B52, dark: 0xF2A7BB)
    static let fence = NSColor.dynamic(light: 0x36597A, dark: 0x9CC3E6)

    private static let maxLength = 400_000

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
    private static let fenceRx = rx(#"^ {0,3}(`{3,}|~{3,})[^\n]*\n[\s\S]*?(?:^ {0,3}\1[ \t]*$|\z)"#)
    private static let frontMatterRx = rx(#"\A---[ \t]*\n[\s\S]*?\n(?:---|\.\.\.)[ \t]*$"#)

    static func baseAttributes(fontSize: CGFloat) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.32
        paragraph.paragraphSpacing = 2
        return [.font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
                .foregroundColor: text,
                .paragraphStyle: paragraph]
    }

    static func apply(to storage: NSTextStorage, fontSize: CGFloat) {
        let full = NSRange(location: 0, length: storage.length)
        let string = storage.string
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.setAttributes(baseAttributes(fontSize: fontSize), range: full)
        guard storage.length <= maxLength else { return }

        let bold = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let semibold = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .semibold)
        let italic = NSFontManager.shared.convert(NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular), toHaveTrait: .italicFontMask)

        func each(_ regex: NSRegularExpression, _ body: (NSTextCheckingResult) -> Void) {
            regex.enumerateMatches(in: string, range: full) { match, _, _ in if let match { body(match) } }
        }

        each(headingRx) { storage.addAttributes([.font: bold, .foregroundColor: heading], range: $0.range) }
        each(headingMarkRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0.range) }
        each(quoteRx) { storage.addAttribute(.foregroundColor, value: muted, range: $0.range) }
        each(listRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0.range) }
        each(taskRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0.range) }
        each(hrRx) { storage.addAttribute(.foregroundColor, value: muted, range: $0.range) }
        each(boldRx) { storage.addAttribute(.font, value: semibold, range: $0.range) }
        each(italicRx) { storage.addAttribute(.font, value: italic, range: $0.range) }
        each(strikeRx) {
            storage.addAttributes([.strikethroughStyle: NSUnderlineStyle.single.rawValue, .foregroundColor: muted], range: $0.range)
        }
        each(linkRx) { storage.addAttribute(.foregroundColor, value: accent, range: $0.range) }
        each(inlineCodeRx) { storage.addAttribute(.foregroundColor, value: code, range: $0.range) }
        // 代码块与 front matter 最后处理，覆盖内部的其他着色
        let plain = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        each(fenceRx) {
            storage.addAttributes([.font: plain, .foregroundColor: fence], range: $0.range)
            storage.removeAttribute(.strikethroughStyle, range: $0.range)
        }
        each(frontMatterRx) { storage.addAttributes([.font: plain, .foregroundColor: muted], range: $0.range) }
    }
}
