import AppKit
import JavaScriptCore

/// 用随应用打包的 highlight.js 分词，颜色画在原生文本视图上。在后台队列里跑，不占主线程
final class SyntaxHighlighter: @unchecked Sendable {
    static let shared = SyntaxHighlighter()
    /// 再长就不着色，避免输入卡顿
    static let limit = 400_000

    struct Span: Sendable, Equatable {
        let range: NSRange
        let scope: String
    }

    private let queue = DispatchQueue(label: "anypeak.highlight", qos: .userInitiated)
    private var context: JSContext?
    /// 测试时指向源码目录
    nonisolated(unsafe) static var scriptURL = Bundle.main.url(forResource: "highlight.min", withExtension: "js", subdirectory: "web")

    /// 扩展名对应的 highlight.js 语言
    static func language(for url: URL?) -> String? {
        guard let url else { return nil }
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent.lowercased()
        let table = ["yml": "yaml", "h": "c", "hpp": "cpp", "cc": "cpp", "m": "objectivec", "mm": "objectivec", "rs": "rust", "py": "python", "rb": "ruby", "kt": "kotlin", "kts": "kotlin",
                     "js": "javascript", "mjs": "javascript", "cjs": "javascript", "jsx": "javascript", "ts": "typescript", "tsx": "typescript", "sh": "bash", "zsh": "bash", "bash": "bash", "fish": "bash",
                     "cs": "csharp", "pl": "perl", "toml": "ini", "ini": "ini", "cfg": "ini", "conf": "ini", "env": "ini", "properties": "ini", "editorconfig": "ini", "json5": "json", "jsonc": "json",
                     "html": "xml", "htm": "xml", "xhtml": "xml", "plist": "xml", "svg": "xml", "vue": "xml", "svelte": "xml", "entitlements": "xml", "patch": "diff", "md": "markdown",
                     "txt": "", "text": "", "log": "", "csv": "", "tsv": "", "srt": "", "lrc": ""]
        if name == "makefile" || ext == "makefile" { return "makefile" }
        if name == "dockerfile" { return "bash" }
        if let mapped = table[ext] { return mapped.isEmpty ? nil : mapped }
        return ext.isEmpty ? nil : ext
    }

    func spans(_ text: String, language: String) async -> [Span] {
        await withCheckedContinuation { next in
            queue.async { next.resume(returning: self.run(text, language: language)) }
        }
    }

    private func run(_ text: String, language: String) -> [Span] {
        if context == nil, let url = Self.scriptURL, let source = try? String(contentsOf: url, encoding: .utf8), let created = JSContext() {
            created.evaluateScript("var window = this, self = this;")
            created.evaluateScript(source)
            // 直接遍历分词树，省去生成和解析 HTML
            created.evaluateScript("""
            function spans(code, language) {
              if (typeof hljs === 'undefined' || !hljs.getLanguage(language)) return [];
              const tree = hljs.highlight(code, { language, ignoreIllegals: true })._emitter.rootNode;
              const out = []; let at = 0;
              const walk = (node, scope) => {
                for (const child of node.children) {
                  if (typeof child === 'string') { if (scope && child.length) out.push(at, child.length, scope); at += child.length; }
                  else walk(child, child.scope || scope);
                }
              };
              walk(tree, '');
              return out;
            }
            """)
            context = created
        }
        guard let items = context?.objectForKeyedSubscript("spans")?.call(withArguments: [text, language])?.toArray() else { return [] }
        return stride(from: 0, to: items.count - 2, by: 3).compactMap { index in
            guard let start = items[index] as? Int, let length = items[index + 1] as? Int, let scope = items[index + 2] as? String else { return nil }
            return Span(range: NSRange(location: start, length: length), scope: scope)
        }
    }

    /// 与预览代码块同一套颜色
    static func color(_ scope: String) -> NSColor? {
        switch scope.split(separator: ".").first.map(String.init) ?? scope {
        case "keyword", "selector-tag", "doctag", "template-tag": return .dynamic(light: 0x7C3AED, dark: 0xC4A1FF)
        case "string", "regexp", "char", "template-variable": return .dynamic(light: 0x0F7B6C, dark: 0x7FD1B9)
        case "number", "literal", "symbol", "bullet": return .dynamic(light: 0xB45309, dark: 0xF5B971)
        case "comment", "quote": return .dynamic(light: 0x7A7F88, dark: 0x858A9A)
        case "title", "section": return .dynamic(light: 0x2457C5, dark: 0x8DB4FF)
        case "type", "built_in", "class": return .dynamic(light: 0xC2410C, dark: 0xFF9E7A)
        case "attr", "attribute", "property", "variable", "params", "selector-attr", "selector-class", "selector-id": return .dynamic(light: 0x0E6A9E, dark: 0x79C6F2)
        case "meta", "operator", "punctuation": return .dynamic(light: 0x6B7280, dark: 0x9AA0AE)
        case "name", "tag": return .dynamic(light: 0x9A3B52, dark: 0xF2A7BB)
        case "addition": return .dynamic(light: 0x15803D, dark: 0x6EE7A0)
        case "deletion": return .dynamic(light: 0xB91C1C, dark: 0xFF8A8A)
        default: return nil
        }
    }
}
