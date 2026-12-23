import AppKit
import UniformTypeIdentifiers

/// 把 MarkPeak 设为 Markdown 文件的默认打开方式。
enum DefaultHandler {
    private static let askedKey = "didAskDefaultHandler"

    static var isDefault: Bool {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: .markdownText) else { return false }
        return app.resolvingSymlinksInPath().standardizedFileURL == Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
    }

    static func makeDefault(showResult: Bool) {
        NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: .markdownText) { error in
            DispatchQueue.main.async {
                guard showResult else { return }
                let alert = NSAlert()
                if let error {
                    alert.alertStyle = .warning
                    alert.messageText = "未能设为默认打开方式"
                    alert.informativeText = error.localizedDescription
                } else {
                    alert.messageText = "已将 \(AppBrand.displayName) 设为 Markdown 默认打开方式"
                    alert.informativeText = "现在双击 .md 文件会直接用 \(AppBrand.displayName) 打开。"
                }
                alert.runModal()
            }
        }
    }

    /// 首次启动时询问一次
    static func promptIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: askedKey), !isDefault else { return }
        defaults.set(true, forKey: askedKey)
        let alert = NSAlert()
        alert.messageText = "将 \(AppBrand.displayName) 设为 Markdown 默认打开方式？"
        alert.informativeText = "之后双击 .md 文件会直接用 \(AppBrand.displayName) 打开。也可以随时在菜单栏的 \(AppBrand.displayName) 菜单中设置。"
        alert.addButton(withTitle: "设为默认")
        alert.addButton(withTitle: "以后再说")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            makeDefault(showResult: false)
        }
    }
}
