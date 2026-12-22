import AppKit
import MarkPeakStyle

/// 应用外观：跟随系统 / 浅色 / 深色。设置全局生效，预览区通过 prefers-color-scheme 跟随。
enum AppearanceMode: String, CaseIterable, Identifiable {
    case system, light, dark

    static let storageKey = "appearance"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    static var current: AppearanceMode {
        AppearanceMode(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .system
    }

    static func set(_ mode: AppearanceMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: storageKey)
        mode.apply()
    }

    func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

extension NSColor {
    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }

    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    /// 与预览页的主题配色保持一致，避免加载时闪白。换主题后要重新取值
    static var markpeakPaper: NSColor { themed(\.paper) }
    static var markpeakEditorBackground: NSColor { themed(\.editor) }
    static var markpeakDivider: NSColor { themed(\.divider) }

    private static func themed(_ color: KeyPath<ReadingTheme.Palette, UInt32>) -> NSColor {
        let theme = ReadingSettings.theme
        return .dynamic(light: theme.light[keyPath: color], dark: theme.dark[keyPath: color])
    }
}
