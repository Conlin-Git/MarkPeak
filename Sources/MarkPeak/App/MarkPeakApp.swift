import AppKit
import SwiftUI

@main
struct MarkPeakApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        DocumentGroup(newDocument: EditableTextDocument.blank()) { file in
            TextDocumentView(document: file.$document, fileURL: file.fileURL)
        }
        .defaultSize(width: 1040, height: 780)
        .commands { MarkPeakCommands() }

        DocumentGroup(viewing: UniversalAssetDocument.self) { file in
            AssetDocumentView(fileURL: file.fileURL)
        }
        .defaultSize(width: 1040, height: 780)

        MenuBarExtra(isInserted: .constant(!OtohaBridge.hosted)) {
            StatusMenu()
        } label: {
            Image(nsImage: StatusMenu.icon)
        }

        Settings { SettingsView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var openingDocument = false
    private var didReopen = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        openingDocument = NSAppleEventManager.shared().currentAppleEvent?.eventID == kAEOpenDocuments
        AppearanceMode.current.apply()
        LaunchAtLogin.shared.detectLaunchSource()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !UnsavedChanges.pending.isEmpty else { return .terminateNow }
        Task { sender.reply(toApplicationShouldTerminate: await UnsavedChanges.confirmAll()) }
        return .terminateLater
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if OtohaBridge.hosted { HostedMode.shared.start() }
        DispatchQueue.global(qos: .utility).async { ClipboardPreview.clean() }
        openingDocument = openingDocument || NSAppleEventManager.shared().currentAppleEvent?.eventID == kAEOpenDocuments
        let initial = NSDocumentController.shared.documents.first { $0.fileURL == nil && !$0.isDocumentEdited }
        DispatchQueue.main.async {
            if let initial, initial.fileURL == nil, !initial.isDocumentEdited {
                initial.close()
            }
            // 双击文件启动时只显示该文件；直接启动应用时弹出打开面板；开机自启动时静默
            DockPolicy.start()
            guard !OtohaBridge.hosted else {
                HostedMode.shared.present(openingDocument: self.openingDocument || self.didReopen)
                return
            }
            // Finder 的打开文稿事件可能晚于首帧，仅延后兜底面板。
            if !self.openingDocument, !LaunchAtLogin.shared.launchedAtLogin, NSDocumentController.shared.documents.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    guard !self.didReopen, NSDocumentController.shared.documents.isEmpty,
                          !NSApp.windows.contains(where: { $0 is NSOpenPanel && $0.isVisible }) else { return }
                    NSApp.activate()
                    NSDocumentController.shared.openDocument(nil)
                }
            }
            DefaultHandler.promptIfNeeded()
            Updater.shared.checkOnLaunchIfNeeded()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        didReopen = true
        if OtohaBridge.hosted {
            HostedMode.shared.showMenu()
            return false
        }
        if !flag {
            NSApp.activate()
            NSDocumentController.shared.openDocument(nil)
        }
        return false
    }
}

struct MarkPeakCommands: Commands {
    @AppStorage("ConlinAutomaticUpdateChecks") private var automaticUpdates = true
    @FocusedObject private var session: MarkdownSession?
    /// 任意格式的当前窗口，通用操作按它支持的能力启用
    @FocusedObject private var viewer: ActiveViewer?
    private func can(_ capability: ViewerCapabilities) -> Bool { viewer?.can(capability) == true }
    @AppStorage(AppearanceMode.storageKey) private var appearance = AppearanceMode.system.rawValue
    @ObservedObject private var launchAtLogin = LaunchAtLogin.shared

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            if !UpdateSchedule.hosted {
                Toggle("每天自动检查更新", isOn: Binding(get: { automaticUpdates }, set: { enabled in
                    automaticUpdates = enabled
                    Updater.shared.schedule.reschedule()
                }))
            }
            if !OtohaBridge.hosted {
                Button("检查更新…") { Task { await Updater.shared.check(userInitiated: true) } }
            }
            Button("设为 Markdown 默认打开方式") { DefaultHandler.makeDefault(showResult: true) }
            Toggle("开机自启动", isOn: Binding(
                get: { launchAtLogin.isEnabled },
                set: { launchAtLogin.setEnabled($0) }))
                .disabled(OtohaBridge.hosted)
        }

        CommandGroup(after: .saveItem) {
            Button("打开文件夹…") { FolderBrowser.shared.chooseFolder(beside: viewer?.session.shell.window) }
                .keyboardShortcut("o", modifiers: [.command, .control])
            Button("预览剪贴板") { ClipboardPreview.open() }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Button("快速打开…") { viewer.map { $0.session.shell.toggleQuickOpen(for: $0.session.fileURL) } }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(viewer == nil)
            Button("与其他文件对比…") { viewer.map { viewer in viewer.session.fileURL.map { CompareWindows.choose(against: $0, beside: viewer.session.shell.window) } } }
                .disabled(viewer?.session.fileURL == nil)
            Button("转为 Markdown 编辑") { viewer?.session.convertToMarkdown() }
                .disabled(!can(.convertToMD))
            Divider()
            Button("刷新本地图片") { session?.refreshImages() }.keyboardShortcut("r").disabled(session == nil)
            Divider()
            Button("导出 PDF…") { session?.exportPDF() }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(session == nil)
            Button("导出 Word…") { session?.exportWord() }
                .disabled(session == nil)
            Button("导出 HTML…") { session?.exportHTML() }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(session == nil)
            Button("导出长图…") { session?.exportImage() }
                .disabled(session == nil)
        }

        CommandGroup(replacing: .printItem) {
            Button("打印…") { viewer?.session.printDocument() }
                .keyboardShortcut("p")
                .disabled(!can(.printable))
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("复制为富文本") { session?.copyRich() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(session == nil)
            Menu("富文本样式") { CopyThemePicker() }
        }

        CommandGroup(replacing: .textEditing) {
            Menu("查找") {
                Group {
                    Button("查找…") { viewer?.session.showFind() }
                        .keyboardShortcut("f")
                    Button("查找下一个") { viewer?.session.findNext() }
                        .keyboardShortcut("g")
                    Button("查找上一个") { viewer?.session.findPrevious() }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                }
                .disabled(!can(.searchable))
                Divider()
                Button("在文件夹中查找…") { FolderBrowser.shared.focusSearch() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
            }
            .disabled(viewer == nil)
        }

        CommandGroup(replacing: .undoRedo) {
            Button("撤销") { performUndo(redo: false) }
                .keyboardShortcut("z")
            Button("重做") { performUndo(redo: true) }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }

        CommandMenu("格式") {
            let enabled = session?.mode.isEditable == true
            Group {
                Button("正文") { session?.format("p") }
                    .keyboardShortcut("0", modifiers: [.command, .option])
                ForEach(1...6, id: \.self) { level in
                    Button("标题 \(level)") { session?.format("h\(level)") }
                        .keyboardShortcut(KeyEquivalent(Character("\(level)")), modifiers: [.command, .option])
                }
            }
            .disabled(!enabled)
            Divider()
            Group {
                Button("粗体") { session?.format("bold") }
                    .keyboardShortcut("b")
                Button("斜体") { session?.format("italic") }
                    .keyboardShortcut("i")
                Button("删除线") { session?.format("strike") }
                    .keyboardShortcut("x", modifiers: [.command, .shift])
                Button("行内代码") { session?.format("code") }
                    .keyboardShortcut("e")
                Button("链接…") { session?.editLink() }
                    .keyboardShortcut("k")
            }
            .disabled(!enabled)
            Divider()
            Group {
                Button("引用") { session?.format("quote") }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Button("无序列表") { session?.format("ul") }
                    .keyboardShortcut("8", modifiers: [.command, .shift])
                Button("有序列表") { session?.format("ol") }
                    .keyboardShortcut("7", modifiers: [.command, .shift])
                Button("任务列表") { session?.format("task") }
                    .keyboardShortcut("9", modifiers: [.command, .shift])
                Button("代码块") { session?.format("codeblock") }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("分割线") { session?.format("hr") }
                Button("表格") { session?.format("table") }
            }
            .disabled(!enabled)
        }

        CommandMenu("简历") { ResumeCommands(session: session) }

        CommandGroup(before: .toolbar) {
            ForEach(MarkdownSession.Mode.allCases) { mode in
                Toggle(mode.title, isOn: Binding(
                    get: { session?.mode == mode },
                    set: { if $0 { session?.mode = mode } }))
                    .keyboardShortcut(mode.shortcut)
                    .disabled(session == nil)
            }
            Divider()
            WindowToggles()
            Divider()
            Picker("外观", selection: Binding(
                get: { appearance },
                set: { AppearanceMode.set(AppearanceMode(rawValue: $0) ?? .system) })) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            Divider()
            Group {
                Button("放大") { viewer?.session.zoomIn() }.keyboardShortcut("+")
                Button("缩小") { viewer?.session.zoomOut() }.keyboardShortcut("-")
                Button("实际大小") { viewer?.session.zoomReset() }.keyboardShortcut("0")
            }
            .disabled(!can(.zoomable))
            Divider()
        }
    }

    /// 与 ⌘Z 使用同一份撤销记录，否则菜单无法撤销直接改动页面的列表、表格等操作
    private func performUndo(redo: Bool) {
        if let session {
            session.undoFromMenu(redo: redo)
        } else {
            NSApp.sendAction(Selector(redo ? "redo:" : "undo:"), to: nil, from: nil)
        }
    }
}

/// 「显示」菜单里的开关，状态变化时单独刷新
private struct WindowToggles: View {
    @ObservedObject private var browser = FolderBrowser.shared
    @ObservedObject private var settings = ReadingSettings.shared

    var body: some View {
        Toggle("文件夹侧栏", isOn: $browser.sidebarVisible)
            .keyboardShortcut("s", modifiers: [.command, .control])
        Toggle("专注模式", isOn: $settings.focusMode)
        Toggle("打字机模式", isOn: $settings.typewriterMode)
        Toggle("字数", isOn: $settings.showsWordCount)
    }
}
