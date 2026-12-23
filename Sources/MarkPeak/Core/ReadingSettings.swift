import AppKit
import MarkPeakStyle

/// 主题、排版和写作偏好。修改后立即作用于所有打开的文稿。
@MainActor
final class ReadingSettings: ObservableObject {
    static let shared = ReadingSettings()

    @Published var style: ReadingStyle {
        didSet {
            guard style != oldValue else { return }
            if !loading { style.save(to: defaults) }
            Self.theme = style.theme
            MarkdownSession.applySettings()
        }
    }
    @Published var focusMode: Bool { didSet { store(focusMode, "focusMode", oldValue) } }
    @Published var typewriterMode: Bool { didSet { store(typewriterMode, "typewriterMode", oldValue) } }
    @Published var showsWordCount: Bool { didSet { store(showsWordCount, "showsWordCount", oldValue) } }
    @Published var restoresPosition: Bool { didSet { store(restoresPosition, "restoresPosition", oldValue) } }
    @Published var copyTheme: CopyTheme { didSet { if !loading { defaults.set(copyTheme.rawValue, forKey: "copyTheme") } } }

    /// 动态颜色在绘制时取当前主题，不能要求在主线程上
    nonisolated(unsafe) static var theme = ReadingTheme.paper

    private let defaults: UserDefaults
    private var loading = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        style = ReadingStyle(defaults: defaults)
        func flag(_ key: String, _ fallback: Bool) -> Bool { defaults.object(forKey: key) as? Bool ?? fallback }
        focusMode = flag("focusMode", false)
        typewriterMode = flag("typewriterMode", false)
        showsWordCount = flag("showsWordCount", true)
        restoresPosition = flag("restoresPosition", true)
        copyTheme = CopyTheme(rawValue: defaults.string(forKey: "copyTheme") ?? "") ?? .plain
        Self.theme = style.theme
    }

    /// 音羽直接改了偏好设置：重新读取并作用于打开的文稿。没存过的项不写回，仍跟随默认值。
    func reload() {
        let fresh = ReadingSettings(defaults: defaults)
        loading = true
        defer { loading = false }
        if style != fresh.style { style = fresh.style }
        if focusMode != fresh.focusMode { focusMode = fresh.focusMode }
        if typewriterMode != fresh.typewriterMode { typewriterMode = fresh.typewriterMode }
        if showsWordCount != fresh.showsWordCount { showsWordCount = fresh.showsWordCount }
        if restoresPosition != fresh.restoresPosition { restoresPosition = fresh.restoresPosition }
        if copyTheme != fresh.copyTheme { copyTheme = fresh.copyTheme }
    }

    private func store(_ value: Bool, _ key: String, _ old: Bool) {
        guard value != old else { return }
        if !loading { defaults.set(value, forKey: key) }
        MarkdownSession.applySettings()
    }

    var writingOptions: [String: Any] { ["focus": focusMode, "typewriter": typewriterMode] }
}

/// 带格式复制的排版样式，名称与 markpeak.js 的 COPY_THEMES 对应
enum CopyTheme: String, CaseIterable, Identifiable {
    case plain, blue, green, orange, ink
    var id: String { rawValue }
    var title: String {
        switch self {
        case .plain: return "默认"
        case .blue: return "雅蓝"
        case .green: return "青绿"
        case .orange: return "暖橙"
        case .ink: return "墨黑"
        }
    }
}
