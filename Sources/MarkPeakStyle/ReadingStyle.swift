import Foundation

/// 阅读主题。网页端的配色在 style.css 的 data-theme 里，这里只保留窗口需要的纸面颜色。
public enum ReadingTheme: String, CaseIterable, Identifiable, Sendable {
    case paper, github, plain, sepia, solarized, nord

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .paper: return "暖白"
        case .github: return "GitHub"
        case .plain: return "素白"
        case .sepia: return "护眼"
        case .solarized: return "Solarized"
        case .nord: return "Nord"
        }
    }

    /// 浅色、深色两组：纸面、源码面板、分隔线、文字、强调色
    public struct Palette: Sendable {
        public let paper: UInt32, editor: UInt32, divider: UInt32, text: UInt32, accent: UInt32
    }

    public var light: Palette {
        switch self {
        case .paper: return Palette(paper: 0xFBFAF7, editor: 0xF6F5F1, divider: 0xE4E1D8, text: 0x24262D, accent: 0x2A6FC9)
        case .github: return Palette(paper: 0xFFFFFF, editor: 0xF6F8FA, divider: 0xD1D9E0, text: 0x1F2328, accent: 0x0969DA)
        case .plain: return Palette(paper: 0xFFFFFF, editor: 0xF7F7F8, divider: 0xE4E4E6, text: 0x222326, accent: 0x33353B)
        case .sepia: return Palette(paper: 0xF5EDDA, editor: 0xEEE4CC, divider: 0xE0D2B4, text: 0x46382A, accent: 0x96521B)
        case .solarized: return Palette(paper: 0xFDF6E3, editor: 0xF6EFDA, divider: 0xE6DFC8, text: 0x4F6169, accent: 0x1B6DA8)
        case .nord: return Palette(paper: 0xF4F6FA, editor: 0xECEFF4, divider: 0xD8DEE9, text: 0x2E3440, accent: 0x3F6A9C)
        }
    }

    public var dark: Palette {
        switch self {
        case .paper: return Palette(paper: 0x18191F, editor: 0x141519, divider: 0x2A2C36, text: 0xD9DBE2, accent: 0x7CC0F5)
        case .github: return Palette(paper: 0x0D1117, editor: 0x151B23, divider: 0x3D444D, text: 0xE6EDF3, accent: 0x4493F8)
        case .plain: return Palette(paper: 0x1C1C1E, editor: 0x242426, divider: 0x3A3A3C, text: 0xE2E2E5, accent: 0xD4D4D8)
        case .sepia: return Palette(paper: 0x221D16, editor: 0x2A231A, divider: 0x3D3427, text: 0xD8CBB4, accent: 0xE0A565)
        case .solarized: return Palette(paper: 0x002B36, editor: 0x06323E, divider: 0x17434F, text: 0xA5B3B3, accent: 0x4FA8DF)
        case .nord: return Palette(paper: 0x2E3440, editor: 0x353C4A, divider: 0x434C5E, text: 0xD8DEE9, accent: 0x88C0D0)
        }
    }
}

/// 主题与排版设置。应用、导出页和访达预览共用同一份偏好。
public struct ReadingStyle: Equatable, Sendable {
    public var theme = ReadingTheme.paper
    /// 空字符串表示系统默认字体
    public var bodyFont = ""
    public var codeFont = ""
    public var fontSize = 16.0
    public var lineHeight = 1.78
    public var width = 780.0

    public static let fontSizes = 12.0...24.0
    public static let lineHeights = 1.3...2.4
    public static let widths = 560.0...1400.0

    private enum Key {
        static let theme = "readingTheme", bodyFont = "readingBodyFont", codeFont = "readingCodeFont"
        static let fontSize = "readingFontSize", lineHeight = "readingLineHeight", width = "readingWidth"
    }

    public init() {}

    public init(defaults: UserDefaults) {
        theme = ReadingTheme(rawValue: defaults.string(forKey: Key.theme) ?? "") ?? .paper
        bodyFont = defaults.string(forKey: Key.bodyFont) ?? ""
        codeFont = defaults.string(forKey: Key.codeFont) ?? ""
        func number(_ key: String, _ range: ClosedRange<Double>, _ fallback: Double) -> Double {
            guard let value = (defaults.object(forKey: key) as? NSNumber)?.doubleValue, value.isFinite else { return fallback }
            return min(range.upperBound, max(range.lowerBound, value))
        }
        fontSize = number(Key.fontSize, Self.fontSizes, fontSize)
        lineHeight = number(Key.lineHeight, Self.lineHeights, lineHeight)
        width = number(Key.width, Self.widths, width)
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(theme.rawValue, forKey: Key.theme)
        defaults.set(bodyFont, forKey: Key.bodyFont)
        defaults.set(codeFont, forKey: Key.codeFont)
        defaults.set(fontSize, forKey: Key.fontSize)
        defaults.set(lineHeight, forKey: Key.lineHeight)
        defaults.set(width, forKey: Key.width)
    }

    /// 只列出与默认值不同的变量，其余由 style.css 决定
    public var variables: [(name: String, value: String)] {
        let base = ReadingStyle()
        var result: [(String, String)] = []
        func font(_ name: String) -> String {
            "\"" + name.filter { !"\"\\;{}<>\n\r".contains($0) } + "\""
        }
        func number(_ value: Double) -> String { String(format: "%g", (value * 100).rounded() / 100) }
        if !bodyFont.isEmpty { result.append(("--font-body", font(bodyFont))) }
        if !codeFont.isEmpty { result.append(("--font-code", font(codeFont))) }
        if fontSize != base.fontSize { result.append(("--font-size", number(fontSize) + "px")) }
        if lineHeight != base.lineHeight { result.append(("--line-height", number(lineHeight))) }
        if width != base.width { result.append(("--content-width", number(width) + "px")) }
        return result
    }

    private static let names = ["--font-body", "--font-code", "--font-size", "--line-height", "--content-width"]

    /// 可在页面加载前注入，也可以随时重新执行
    public var script: String {
        let values = Dictionary(uniqueKeysWithValues: variables.map { ($0.name, $0.value) })
        let json = (try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let names = Self.names.map { "'\($0)'" }.joined(separator: ",")
        return """
        (() => {
          const root = document.documentElement, values = \(json);
          root.dataset.theme = '\(theme.rawValue)';
          for (const name of [\(names)]) values[name] ? root.style.setProperty(name, values[name]) : root.style.removeProperty(name);
          window.MarkPeak?.restyled();
        })();
        """
    }

    /// 导出 HTML 时写在 <html> 上的属性
    public var htmlAttributes: String {
        let css = variables.map { "\($0.name): \($0.value)" }.joined(separator: "; ")
            .replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
        return " data-theme=\"\(theme.rawValue)\"" + (css.isEmpty ? "" : " style=\"\(css)\"")
    }
}
