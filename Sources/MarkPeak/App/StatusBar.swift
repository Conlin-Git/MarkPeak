import AppKit
import SwiftUI

/// 状态栏应用：常驻菜单栏；有文档窗口时出现在程序坞和 ⌘Tab 中（并显示应用菜单），最后一个文档窗口关闭后从程序坞隐去。
/// Info.plist 设了 LSUIElement，启动时不在程序坞，避免开机自启动时程序坞图标闪现。
@MainActor
enum DockPolicy {
    private static var started = false
    private static var pending: DispatchWorkItem?

    /// 启动收尾（关掉空白「未命名」文档）之后再开始跟随窗口切换，避免启动瞬间程序坞图标一闪。
    static func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.willCloseNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { scheduleUpdate() }
            }
        }
        update()
    }

    private static func scheduleUpdate() {
        pending?.cancel()
        let work = DispatchWorkItem { update() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private static var hasDocumentWindow: Bool {
        NSDocumentController.shared.documents
            .flatMap { $0.windowControllers.compactMap(\.window) }
            .contains { $0.isVisible || $0.isMiniaturized }
    }

    static func update() {
        let target: NSApplication.ActivationPolicy = hasDocumentWindow ? .regular : .accessory
        guard NSApp.activationPolicy() != target else { return }
        NSApp.setActivationPolicy(target)
        if target == .regular { NSApp.activate() }
    }
}

/// 状态栏菜单
struct StatusMenu: View {
    @ObservedObject private var launchAtLogin = LaunchAtLogin.shared

    var body: some View {
        Button("打开…") {
            NSApp.activate()
            NSDocumentController.shared.openDocument(nil)
        }
        Menu("最近打开") {
            ForEach(NSDocumentController.shared.recentDocumentURLs.prefix(12), id: \.self) { url in
                Button(url.lastPathComponent) {
                    NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                        guard let error else { return }
                        NSApp.activate()
                        NSAlert(error: error).runModal()
                    }
                }
            }
        }
        Button("预览剪贴板") { ClipboardPreview.open() }
        Button("新建") {
            NSApp.activate()
            NSDocumentController.shared.newDocument(nil)
        }
        Menu("新建简历") {
            ForEach(ResumeTemplate.allCases) { template in Button(template.title) { template.create() } }
        }
        Divider()
        Toggle("开机自启动", isOn: Binding(
            get: { launchAtLogin.isEnabled },
            set: { launchAtLogin.setEnabled($0) }))
        Button("设为 Markdown 默认打开方式") {
            NSApp.activate()
            DefaultHandler.makeDefault(showResult: true)
        }
        SettingsLink { Text("设置…") }
        Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
        Divider()
        Button("关于 \(AppBrand.displayName)") {
            NSApp.activate()
            NSApp.orderFrontStandardAboutPanel(nil)
        }
        Button("退出 \(AppBrand.displayName)") { NSApp.terminate(nil) }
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
        image.accessibilityDescription = AppBrand.displayName
        return image
    }()
}
