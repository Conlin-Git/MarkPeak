import AppKit
import SwiftUI

@main
struct MarkPeakApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        DocumentGroup(newDocument: MarkdownDocument()) { file in
            ContentView(document: file.$document, fileURL: file.fileURL)
        }
        .defaultSize(width: 1040, height: 780)
        .commands { MarkPeakCommands() }

        MenuBarExtra {
            StatusMenu()
        } label: {
            Image(nsImage: StatusMenu.icon)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        AppearanceMode.current.apply()
        LaunchAtLogin.shared.detectLaunchSource()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            Self.closePristineUntitledDocuments()
            // 双击文件启动时只显示该文件；直接启动应用时弹出打开面板；开机自启动时静默
            DockPolicy.start()
            if NSDocumentController.shared.documents.isEmpty, !LaunchAtLogin.shared.launchedAtLogin {
                NSApp.activate()
                NSDocumentController.shared.openDocument(nil)
            }
            DefaultHandler.promptIfNeeded()
            Updater.shared.checkOnLaunchIfNeeded()
        }
    }

    /// DocumentGroup 启动时总会新建一个空白「未命名」文档，这里把未编辑过的关掉
    private static func closePristineUntitledDocuments() {
        for document in NSDocumentController.shared.documents where document.fileURL == nil && !document.isDocumentEdited {
            document.windowControllers.forEach { $0.window?.close() }
            document.close()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.activate()
            NSDocumentController.shared.openDocument(nil)
        }
        return false
    }
}

struct MarkPeakCommands: Commands {
    @FocusedObject private var session: DocumentSession?
    @AppStorage(AppearanceMode.storageKey) private var appearance = AppearanceMode.system.rawValue
    @ObservedObject private var launchAtLogin = LaunchAtLogin.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
            Button("设为 Markdown 默认打开方式") { DefaultHandler.makeDefault(showResult: true) }
            Toggle("开机自启动", isOn: Binding(
                get: { launchAtLogin.isEnabled },
                set: { launchAtLogin.setEnabled($0) }))
        }

        CommandGroup(after: .saveItem) {
            Divider()
            Button("导出 PDF…") { session?.exportPDF() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(session == nil)
            Button("导出 HTML…") { session?.exportHTML() }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(session == nil)
        }

        CommandGroup(replacing: .printItem) {
            Button("打印…") { session?.printDocument() }
                .keyboardShortcut("p")
                .disabled(session == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("复制为富文本") { session?.copyRich() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(session == nil)
        }

        CommandGroup(before: .toolbar) {
            ForEach(DocumentSession.Mode.allCases) { mode in
                Toggle(mode.title, isOn: Binding(
                    get: { session?.mode == mode },
                    set: { if $0 { session?.mode = mode } }))
                    .keyboardShortcut(mode.shortcut)
                    .disabled(session == nil)
            }
            Divider()
            Picker("外观", selection: Binding(
                get: { appearance },
                set: { AppearanceMode.set(AppearanceMode(rawValue: $0) ?? .system) })) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            Divider()
            Button("放大") { session.map { $0.setZoom($0.zoom + 0.1) } }
                .keyboardShortcut("+")
                .disabled(session == nil)
            Button("缩小") { session.map { $0.setZoom($0.zoom - 0.1) } }
                .keyboardShortcut("-")
                .disabled(session == nil)
            Button("实际大小") { session?.setZoom(1) }
                .keyboardShortcut("0")
                .disabled(session == nil)
            Divider()
        }
    }
}
