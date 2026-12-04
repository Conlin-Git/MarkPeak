import AppKit

/// 分栏左侧源码的格式工具：按 Markdown 语法插入 / 去除标记，并给出光标处的格式状态（工具栏高亮用）。
/// 所有改动经 shouldChangeText / didChangeText，可撤销，并照常写回文档。
@MainActor
enum SourceFormatter {
    private static func rx(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    }

    private static let headingPrefixRx = rx(#"^ {0,3}(#{1,6})(?:[ \t]+|$)"#)
    private static let quotePrefixRx = rx(#"^( {0,3})> ?"#)
    private static let listPrefixRx = rx(#"^([ \t]*)(?:[-*+]|\d{1,9}[.)])[ \t]+(?:\[[ xX]\][ \t]+)?"#)
    private static let taskRx = rx(#"^[ \t]*[-*+][ \t]+\[[ xX]\](?:[ \t]|$)"#)
    private static let bulletRx = rx(#"^[ \t]*[-*+][ \t]+"#)
    private static let orderedRx = rx(#"^[ \t]*\d{1,9}[.)][ \t]+"#)
    private static let fenceLineRx = rx(#"^ {0,3}(`{3,}|~{3,})"#)

    /// 行内格式：标记、匹配整段的正则、正文所在的捕获组
    private struct Inline {
        let marker: String
        let regex: NSRegularExpression
        let content: Int
    }

    private static let inlines: [String: Inline] = [
        "bold": Inline(marker: "**", regex: rx(#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#), content: 2),
        "italic": Inline(marker: "*", regex: rx(#"(?<![*\w])\*(?=[^\s*])([^*\n]+?)(?<=[^\s*])\*(?![*\w])"#), content: 1),
        "strike": Inline(marker: "~~", regex: rx(#"~~(?=\S)(.+?)(?<=\S)~~"#), content: 1),
        "code": Inline(marker: "`", regex: rx(#"(`+)(?!`)(.+?)(?<!`)\1(?!`)"#), content: 2),
    ]
    private static let linkRx = rx(#"(?<!!)\[([^\]\n]*)\]\(([^)\n]*)\)"#)

    // MARK: 状态

    static func state(of textView: NSTextView) -> DocumentSession.FormatState {
        var state = DocumentSession.FormatState()
        state.inside = true
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        if fence(in: text, at: selection.location) != nil {
            state.block = "pre"
            return state
        }
        let lineRange = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let line = text.substring(with: lineRange).trimmingCharacters(in: .newlines)
        if let match = first(headingPrefixRx, in: line) {
            state.block = "h\(match.range(at: 1).length)"
        }
        var body = line
        if first(quotePrefixRx, in: line) != nil {
            state.quote = true
            body = quotePrefixRx.stringByReplacingMatches(in: line, range: NSRange(location: 0, length: (line as NSString).length), withTemplate: "")
        }
        state.list = listKind(body) ?? ""

        let local = NSRange(location: selection.location - lineRange.location, length: selection.length)
        func covers(_ regex: NSRegularExpression) -> Bool {
            regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length)).contains { contains($0.range, local) }
        }
        state.bold = covers(inlines["bold"]!.regex)
        state.italic = covers(inlines["italic"]!.regex)
        state.strike = covers(inlines["strike"]!.regex)
        state.code = covers(inlines["code"]!.regex)
        state.link = covers(linkRx)
        return state
    }

    // MARK: 操作

    static func apply(_ command: String, in textView: NSTextView) {
        switch command {
        case "bold", "italic", "strike", "code":
            toggleInline(command, in: textView)
        case "p":
            setHeading(0, in: textView)
        case "h1", "h2", "h3", "h4", "h5", "h6":
            setHeading(Int(command.dropFirst()) ?? 1, in: textView)
        case "quote":
            toggleQuote(in: textView)
        case "ul", "ol", "task":
            toggleList(command, in: textView)
        case "codeblock":
            toggleCodeBlock(in: textView)
        case "hr":
            insertBlock("---", in: textView, select: nil)
        case "table":
            let table = "| 列 1 | 列 2 | 列 3 |\n| --- | --- | --- |\n|  |  |  |\n|  |  |  |"
            insertBlock(table, in: textView, select: NSRange(location: 2, length: 3))
        default:
            // 表格增删行列只在右侧可视化编辑中提供
            break
        }
    }

    /// 光标处已有的链接：整段范围、文字、地址
    static func link(in textView: NSTextView) -> (range: NSRange, text: String, href: String)? {
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let lineRange = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let line = text.substring(with: lineRange)
        let local = NSRange(location: selection.location - lineRange.location, length: selection.length)
        guard let match = linkRx.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            .first(where: { contains($0.range, local) }) else { return nil }
        let ns = line as NSString
        return (NSRange(location: match.range.location + lineRange.location, length: match.range.length),
                ns.substring(with: match.range(at: 1)), ns.substring(with: match.range(at: 2)))
    }

    /// 设置链接：url 为空时移除已有链接（保留文字）
    static func applyLink(_ url: String, in textView: NSTextView) {
        if let existing = link(in: textView) {
            if url.isEmpty {
                replace(textView, existing.range, with: existing.text,
                        select: NSRange(location: existing.range.location, length: (existing.text as NSString).length))
            } else {
                let markdown = "[\(existing.text)](\(destination(url)))"
                replace(textView, existing.range, with: markdown,
                        select: NSRange(location: existing.range.location + 1, length: (existing.text as NSString).length))
            }
            return
        }
        guard !url.isEmpty else { return }
        let selection = textView.selectedRange()
        let selected = (textView.string as NSString).substring(with: selection)
        let label = selected.isEmpty || selected.contains("\n") ? url : selected
        replace(textView, selection, with: "[\(label)](\(destination(url)))",
                select: NSRange(location: selection.location + 1, length: (label as NSString).length))
    }

    /// 图片是行内节点。保持在同一行，才能保留标题、列表和表格的结构。
    static func imageMarkdown(path: String, alt: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/-._~"))
        let destination = path.addingPercentEncoding(withAllowedCharacters: allowed)!
        let special = CharacterSet(charactersIn: #"[]\|&*_`~<>!"#).union(.controlCharacters)
        let label = alt.unicodeScalars.map { special.contains($0) ? "&#\($0.value);" : String($0) }.joined()
        return "![\(label)](\(destination))"
    }

    static func insertImages(_ markdown: String, in textView: NSTextView) {
        guard !markdown.isEmpty else { return }
        let selection = textView.selectedRange()
        replace(textView, selection, with: markdown,
                select: NSRange(location: selection.location + (markdown as NSString).length, length: 0))
    }

    // MARK: 行内

    private static func toggleInline(_ command: String, in textView: NSTextView) {
        guard let inline = inlines[command] else { return }
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let marker = inline.marker
        let length = (marker as NSString).length

        // 光标 / 选区落在已有格式里：去掉这段格式
        let lineRange = text.lineRange(for: NSRange(location: selection.location, length: 0))
        if NSMaxRange(selection) <= NSMaxRange(lineRange) {
            let line = text.substring(with: lineRange)
            let local = NSRange(location: selection.location - lineRange.location, length: selection.length)
            if let match = inline.regex.matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
                .first(where: { contains($0.range, local) }) {
                let content = (line as NSString).substring(with: match.range(at: inline.content))
                let whole = NSRange(location: match.range.location + lineRange.location, length: match.range.length)
                let contentStart = match.range(at: inline.content).location + lineRange.location
                let offset = contentStart - whole.location
                let newSelection = NSRange(location: max(whole.location, selection.location - offset),
                                           length: min(selection.length, (content as NSString).length))
                replace(textView, whole, with: content, select: newSelection)
                return
            }
        }

        let selected = text.substring(with: selection)
        if selection.length == 0 {
            // 光标在一对空标记中间：删除这对标记
            if selection.location >= length, selection.location + length <= text.length,
               text.substring(with: NSRange(location: selection.location - length, length: length)) == marker,
               text.substring(with: NSRange(location: selection.location, length: length)) == marker {
                replace(textView, NSRange(location: selection.location - length, length: length * 2), with: "",
                        select: NSRange(location: selection.location - length, length: 0))
            } else {
                replace(textView, selection, with: marker + marker,
                        select: NSRange(location: selection.location + length, length: 0))
            }
            return
        }
        // 多行选区逐行加标记会产生不成对的符号，按行分别包裹
        let pieces = selected.components(separatedBy: "\n")
        let wrapped = pieces.map { $0.trimmingCharacters(in: .whitespaces).isEmpty ? $0 : marker + $0 + marker }.joined(separator: "\n")
        if pieces.count == 1 {
            replace(textView, selection, with: wrapped, select: NSRange(location: selection.location + length, length: selection.length))
        } else {
            replace(textView, selection, with: wrapped, select: NSRange(location: selection.location, length: (wrapped as NSString).length))
        }
    }

    // MARK: 按行

    /// 对选区覆盖的整行做变换；单行且无选区时光标保持在原来距行尾的位置
    private static func transformLines(_ textView: NSTextView, _ body: ([String]) -> [String]) {
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let block = text.lineRange(for: selection)
        var original = text.substring(with: block)
        let newline = original.hasSuffix("\n")
        if newline { original.removeLast() }
        let lines = original.components(separatedBy: "\n")
        let result = body(lines).joined(separator: "\n")
        let resultLength = (result as NSString).length
        let replacement = result + (newline ? "\n" : "")
        let select: NSRange
        if lines.count == 1, selection.length == 0 {
            let fromEnd = block.location + (original as NSString).length - selection.location
            select = NSRange(location: block.location + max(0, resultLength - fromEnd), length: 0)
        } else {
            select = NSRange(location: block.location, length: resultLength)
        }
        replace(textView, block, with: replacement, select: select)
    }

    private static func setHeading(_ level: Int, in textView: NSTextView) {
        transformLines(textView) { lines in
            lines.map { line in
                if lines.count > 1, line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
                let stripped = replacing(headingPrefixRx, in: line, with: "")
                return level == 0 ? stripped : String(repeating: "#", count: level) + " " + stripped
            }
        }
    }

    private static func toggleQuote(in textView: NSTextView) {
        transformLines(textView) { lines in
            let content = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let quoted = !content.isEmpty && content.allSatisfy { first(quotePrefixRx, in: $0) != nil }
            return lines.map { line in
                if quoted { return replacing(quotePrefixRx, in: line, with: "$1") }
                return line.trimmingCharacters(in: .whitespaces).isEmpty ? ">" : "> " + line
            }
        }
    }

    private static func listKind(_ line: String) -> String? {
        if first(taskRx, in: line) != nil { return "task" }
        if first(bulletRx, in: line) != nil { return "ul" }
        if first(orderedRx, in: line) != nil { return "ol" }
        return nil
    }

    private static func toggleList(_ kind: String, in textView: NSTextView) {
        transformLines(textView) { lines in
            let content = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let already = !content.isEmpty && content.allSatisfy { listKind($0) == kind }
            var number = 0
            return lines.map { line in
                if lines.count > 1, line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
                let ns = line as NSString
                var indent = ""
                var rest = line
                if let match = first(listPrefixRx, in: line) {
                    indent = ns.substring(with: match.range(at: 1))
                    rest = ns.substring(from: match.range.location + match.range.length)
                } else {
                    let trimmed = line.drop { $0 == " " || $0 == "\t" }
                    indent = String(line.prefix(line.count - trimmed.count))
                    rest = String(trimmed)
                }
                if already { return indent + rest }
                number += 1
                switch kind {
                case "ol": return indent + "\(number). " + rest
                case "task": return indent + "- [ ] " + rest
                default: return indent + "- " + rest
                }
            }
        }
    }

    // MARK: 代码块

    /// 光标所在的围栏代码块：开始行、结束行（未闭合时为 nil）
    private static func fence(in text: NSString, at location: Int) -> (open: NSRange, close: NSRange?)? {
        var open: (range: NSRange, char: Character, count: Int)?
        var index = 0
        while index < text.length {
            let line = text.lineRange(for: NSRange(location: index, length: 0))
            if open == nil, line.location > location { return nil }
            let content = text.substring(with: line).trimmingCharacters(in: .newlines)
            if let match = first(fenceLineRx, in: content) {
                let ns = content as NSString
                let marks = ns.substring(with: match.range(at: 1))
                if let current = open {
                    let rest = ns.substring(from: NSMaxRange(match.range))
                    if marks.first == current.char, marks.count >= current.count, rest.trimmingCharacters(in: .whitespaces).isEmpty {
                        if location >= current.range.location, location <= line.location + ns.length {
                            return (current.range, line)
                        }
                        open = nil
                    }
                } else {
                    open = (line, marks.first!, marks.count)
                }
            }
            index = NSMaxRange(line)
        }
        if let current = open, location >= current.range.location { return (current.range, nil) }
        return nil
    }

    private static func toggleCodeBlock(in textView: NSTextView) {
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        if let block = fence(in: text, at: selection.location) {
            // 已在代码块里：去掉上下两行围栏
            let end = block.close.map { NSMaxRange($0) } ?? text.length
            let whole = NSRange(location: block.open.location, length: end - block.open.location)
            let innerStart = NSMaxRange(block.open)
            let innerEnd = block.close?.location ?? text.length
            var inner = innerEnd > innerStart ? text.substring(with: NSRange(location: innerStart, length: innerEnd - innerStart)) : ""
            if block.close != nil, !inner.isEmpty, text.substring(with: block.close!).hasSuffix("\n") == false, inner.hasSuffix("\n") {
                inner.removeLast()
            }
            let caret = max(block.open.location, min(selection.location - (innerStart - block.open.location), block.open.location + (inner as NSString).length))
            replace(textView, whole, with: inner, select: NSRange(location: caret, length: 0))
            return
        }
        let block = text.lineRange(for: selection)
        var body = text.substring(with: block)
        let newline = body.hasSuffix("\n")
        if newline { body.removeLast() }
        let wrapped = "```\n" + body + "\n```" + (newline ? "\n" : "")
        let select = body.isEmpty
            ? NSRange(location: block.location + 4, length: 0)
            : NSRange(location: block.location + 4, length: (body as NSString).length)
        replace(textView, block, with: wrapped, select: select)
    }

    // MARK: 块插入

    /// 在当前行之后插入独立的块（前后留空行）；当前行为空时直接写在当前行。select 为块内相对位置
    private static func insertBlock(_ block: String, in textView: NSTextView, select: NSRange?) {
        let text = textView.string as NSString
        let selection = textView.selectedRange()
        let line = text.lineRange(for: NSRange(location: NSMaxRange(selection), length: 0))
        var content = text.substring(with: line)
        let newline = content.hasSuffix("\n")
        if newline { content.removeLast() }
        let contentEnd = line.location + (content as NSString).length
        let blockLength = (block as NSString).length
        let insertion: String
        let range: NSRange
        let blockStart: Int
        if content.trimmingCharacters(in: .whitespaces).isEmpty {
            range = NSRange(location: line.location, length: (content as NSString).length)
            insertion = block + (newline ? "" : "\n")
            blockStart = line.location
        } else {
            range = NSRange(location: contentEnd, length: 0)
            insertion = "\n\n" + block + (newline ? "\n" : "\n")
            blockStart = contentEnd + 2
        }
        let target = select.map { NSRange(location: blockStart + $0.location, length: $0.length) }
            ?? NSRange(location: blockStart + blockLength + 1, length: 0)
        replace(textView, range, with: insertion, select: target)
    }

    // MARK: 工具

    private static func replace(_ textView: NSTextView, _ range: NSRange, with string: String, select: NSRange) {
        guard textView.shouldChangeText(in: range, replacementString: string) else { return }
        textView.textStorage?.replaceCharacters(in: range, with: string)
        textView.didChangeText()
        let length = (textView.string as NSString).length
        let location = min(max(0, select.location), length)
        textView.setSelectedRange(NSRange(location: location, length: min(select.length, length - location)))
        textView.scrollRangeToVisible(textView.selectedRange())
    }

    private static func first(_ regex: NSRegularExpression, in string: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: string, range: NSRange(location: 0, length: (string as NSString).length))
    }

    private static func replacing(_ regex: NSRegularExpression, in string: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: string, range: NSRange(location: 0, length: (string as NSString).length), withTemplate: template)
    }

    /// 光标落在范围内部（不含两端），或选区完全在范围内
    private static func contains(_ range: NSRange, _ selection: NSRange) -> Bool {
        if selection.length == 0 {
            return selection.location > range.location && selection.location < NSMaxRange(range)
        }
        return selection.location >= range.location && NSMaxRange(selection) <= NSMaxRange(range)
    }

    /// 链接地址含空格或括号时用尖括号包住
    private static func destination(_ url: String) -> String {
        url.contains(where: { $0 == " " || $0 == "(" || $0 == ")" }) ? "<\(url)>" : url
    }
}
