import AppKit
import SwiftUI

/// 由音羽打开时的行为：没有菜单栏图标，菜单在鼠标处弹出，设置嵌在音羽窗口里，文稿都关闭后自动退出。
@MainActor
final class HostedMode: NSObject {
    static let shared = HostedMode()
    /// 没有文稿和窗口多久后退出
    static let idleLimit: TimeInterval = 180
    private var window: NSWindow?
    private var idleSince: Date?
    private var menuShown = false

    func start() {
        OtohaBridge.shared.start(.init(
            settings: { [weak self] in self?.showSettings() },
            action: { [weak self] in self?.perform($0) },
            changed: { Self.apply($0) },
            state: { [:] }))
        NotificationCenter.default.addObserver(self, selector: #selector(used), name: NSApplication.didBecomeActiveNotification, object: nil)
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.quitIfIdle() } }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .default)
    }

    /// 启动收尾后按音羽的意图显示界面；双击文件启动时只显示那份文稿
    func present(openingDocument: Bool) {
        switch OtohaBridge.launch() {
        case .settings: showSettings()
        case .action(let id): perform(id)
        case .background: break
        case .menu:
            guard !openingDocument else { return }
            // 打开文稿的事件可能晚于首帧
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard !self.menuShown, NSDocumentController.shared.documents.isEmpty,
                      !NSApp.windows.contains(where: { $0 is NSOpenPanel && $0.isVisible }) else { return }
                self.showMenu()
            }
        }
    }

    /// 音羽已经把新值写进偏好设置，这里让打开的文稿跟上
    static func apply(_ key: String) {
        if key == AppearanceMode.storageKey { AppearanceMode.current.apply() } else { ReadingSettings.shared.reload() }
    }

    private func perform(_ id: String) {
        guard id == "makeDefault" else { return }
        NSApp.activate()
        DefaultHandler.makeDefault(showResult: true)
    }

    private func showSettings() {
        used()
        if window == nil {
            let created = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            created.title = "\(AppBrand.displayName) 设置"
            created.styleMask = [.titled, .closable, .miniaturizable]
            created.isReleasedWhenClosed = false
            created.center()
            window = created
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    // MARK: 空闲退出

    @objc private func used() { idleSince = nil }

    static func isIdle(documents: Int, windows: [NSWindow], modal: Bool) -> Bool {
        documents == 0 && !modal && !windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.level == .normal }
    }

    private func quitIfIdle() {
        guard Self.isIdle(documents: NSDocumentController.shared.documents.count, windows: NSApp.windows, modal: NSApp.modalWindow != nil) else {
            idleSince = nil
            return
        }
        guard let since = idleSince else { idleSince = Date(); return }
        if Date().timeIntervalSince(since) >= Self.idleLimit { NSApp.terminate(nil) }
    }

    // MARK: 菜单

    func showMenu() {
        used()
        menuShown = true
        menu().popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    /// 与独立版菜单栏菜单一致，只少由音羽管理的开机自启动和检查更新
    func menu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, _ value: Any? = nil, to target: NSMenu) -> NSMenuItem {
            let item = target.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = value
            return item
        }
        func submenu(_ title: String) -> NSMenu {
            let child = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = child
            return child
        }
        _ = add("打开…", #selector(openFile), to: menu)
        let recent = NSDocumentController.shared.recentDocumentURLs.prefix(12)
        if !recent.isEmpty {
            let list = submenu("最近打开")
            for url in recent { _ = add(url.lastPathComponent, #selector(openRecent(_:)), url, to: list) }
        }
        _ = add("预览剪贴板", #selector(previewClipboard), to: menu)
        _ = add("新建", #selector(newFile), to: menu)
        let resumes = submenu("新建简历")
        for template in ResumeTemplate.allCases { _ = add(template.title, #selector(newResume(_:)), template.rawValue, to: resumes) }
        menu.addItem(.separator())
        let looks = submenu("外观")
        for mode in AppearanceMode.allCases {
            add(mode.title, #selector(setAppearance(_:)), mode.rawValue, to: looks).state = mode == .current ? .on : .off
        }
        _ = add("设为 Markdown 默认打开方式", #selector(makeDefault), to: menu)
        _ = add("设置…", #selector(openSettings), to: menu)
        menu.addItem(.separator())
        _ = add("关于 \(AppBrand.displayName)", #selector(about), to: menu)
        _ = add("退出 \(AppBrand.displayName)", #selector(quit), to: menu)
        return menu
    }

    @objc private func openFile() { NSApp.activate(); NSDocumentController.shared.openDocument(nil) }
    @objc private func previewClipboard() { ClipboardPreview.open() }
    @objc private func newFile() { NSApp.activate(); NSDocumentController.shared.newDocument(nil) }
    @objc private func makeDefault() { perform("makeDefault") }
    @objc private func openSettings() { showSettings() }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func about() { NSApp.activate(); NSApp.orderFrontStandardAboutPanel(nil) }
    @objc private func newResume(_ sender: NSMenuItem) {
        (sender.representedObject as? String).flatMap(ResumeTemplate.init(rawValue:))?.create()
    }
    @objc private func setAppearance(_ sender: NSMenuItem) {
        (sender.representedObject as? String).flatMap(AppearanceMode.init(rawValue:)).map(AppearanceMode.set)
    }
    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            guard let error else { return }
            NSApp.activate()
            NSAlert(error: error).runModal()
        }
    }
}
