import AppKit
import SwiftUI

/// 状态栏菜单（与程序坞图标同时存在，参考 Swayframe）
struct StatusMenu: View {
    @ObservedObject private var launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        Button("打开…") {
            NSApp.activate()
            NSDocumentController.shared.openDocument(nil)
        }
        Button("新建") {
            NSApp.activate()
            NSDocumentController.shared.newDocument(nil)
        }
        Divider()
        Toggle("开机自启动", isOn: Binding(
            get: { launchAtLogin.isEnabled },
            set: { launchAtLogin.setEnabled($0) }))
        Button("设为 Markdown 默认打开方式") {
            NSApp.activate()
            DefaultHandler.makeDefault(showResult: true)
        }
        Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
        Divider()
        Button("关于 MarkPeak") {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        }
        Button("退出 MarkPeak") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    /// 菜单栏图标：MarkPeak 的 M 双峰剪影（模板图，随菜单栏深浅自动变色）。
    static let icon: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
            let m = NSBezierPath()
            m.move(to: NSPoint(x: 1, y: 1.5))
            m.line(to: NSPoint(x: 6.5, y: 14))
            m.line(to: NSPoint(x: 10, y: 7.5))
            m.line(to: NSPoint(x: 13.5, y: 14))
            m.line(to: NSPoint(x: 19, y: 1.5))
            m.line(to: NSPoint(x: 15.6, y: 1.5))
            m.line(to: NSPoint(x: 13.5, y: 6.6))
            m.line(to: NSPoint(x: 10, y: 0.8))
            m.line(to: NSPoint(x: 6.5, y: 6.6))
            m.line(to: NSPoint(x: 4.4, y: 1.5))
            m.close()
            NSColor.black.setFill()
            m.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "MarkPeak"
        return image
    }()
}
