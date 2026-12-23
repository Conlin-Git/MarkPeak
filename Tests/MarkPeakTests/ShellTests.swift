import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import MarkPeak

/// 应用外壳：文件夹监听、未保存保护、安装位置和文件类型声明
@MainActor
final class ShellTests: XCTestCase {
    private var folder: URL!
    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("shell-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }
    private func spin(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: 文件夹监听

    func testFolderChangesStillRefresh() throws {
        let store = FolderStore(root: folder)
        spin(3) { store.loaded }
        XCTAssertTrue(store.content.files.isEmpty)
        spin(0.3)
        try Data("# a".utf8).write(to: folder.appendingPathComponent("新.md"))
        spin(6) { !store.content.files.isEmpty }
        XCTAssertEqual(store.content.files.map(\.name), ["新.md"])
    }

    /// 监听在后台线程释放，同时主线程正在送达事件
    func testReleasingOffTheMainThreadWhileEventsArrive() throws {
        final class Holder: @unchecked Sendable { var store: FolderStore?; init(_ store: FolderStore) { self.store = store } }
        let root = folder!, group = DispatchGroup()
        let writer = Task.detached { for index in 0..<4000 where !Task.isCancelled { try? Data().write(to: root.appendingPathComponent("\(index % 40).md")); try? FileManager.default.removeItem(at: root.appendingPathComponent("\(index % 40).md")) } }
        for round in 0..<60 {
            let holder = Holder(FolderStore(root: root, scanner: { _ in .init() }))
            group.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.75 + Double(round % 10) * 0.02) { holder.store = nil; group.leave() }
            spin(0.015)
        }
        spin(1.5)
        writer.cancel()
        XCTAssertEqual(group.wait(timeout: .now() + 2), .success)
    }

    // MARK: 未保存保护

    private final class Draft: SavableSession {
        let kind = FileKind.pdf, shell = ShellState(), capabilities: ViewerCapabilities = [.editable]
        var fileURL: URL?
        var hasUnsavedChanges = false
        var saved = 0
        func save() async throws { saved += 1; hasUnsavedChanges = false }
        func discardChanges() { hasUnsavedChanges = false }
    }
    private func window() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }
    private func guarded(_ window: NSWindow) -> Bool { window.delegate.map { String(describing: type(of: $0)) } == "CloseGuard" }

    /// 有未保存修改的窗口没有正常关闭就释放，之后的窗口仍要受保护
    func testEveryDirtyWindowIsGuardedEvenIfAnAddressIsReused() {
        for _ in 0..<200 {
            autoreleasepool {
                let draft = Draft(), window = window()
                draft.shell.window = window
                draft.hasUnsavedChanges = true
                UnsavedChanges.update(draft)
                XCTAssertTrue(guarded(window))
            }
        }
    }

    func testChangesMadeBeforeTheWindowIsKnownAreGuardedLater() {
        let draft = Draft(), window = window()
        draft.hasUnsavedChanges = true
        UnsavedChanges.update(draft)
        XCTAssertFalse(guarded(window))
        draft.shell.window = window
        UnsavedChanges.attached(to: window)
        XCTAssertTrue(guarded(window))
        XCTAssertTrue(window.isDocumentEdited)
        draft.hasUnsavedChanges = false
        UnsavedChanges.update(draft)
        XCTAssertFalse(guarded(window))
        XCTAssertFalse(window.isDocumentEdited)
    }

    func testSaveShortcutIgnoresCapsLock() {
        func matches(_ flags: CGEventFlags, _ key: CGKeyCode = 1) -> Bool {
            let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: key, keyDown: true)!
            event.flags = flags
            return UnsavedChanges.isSave(NSEvent(cgEvent: event)!)
        }
        XCTAssertTrue(matches(.maskCommand))
        XCTAssertTrue(matches([.maskCommand, .maskAlphaShift]))
        XCTAssertFalse(matches([.maskCommand, .maskShift]))
        XCTAssertFalse(matches([.maskCommand, .maskAlternate]))
        XCTAssertFalse(matches([]))
        XCTAssertFalse(matches(.maskCommand, 2))
    }

    // MARK: 安装位置

    func testOnlyTemporaryPlacesAreOffered() {
        let home = URL(fileURLWithPath: "/Users/someone")
        func temporary(_ path: String) -> Bool { InstallLocation.isTemporary(URL(fileURLWithPath: path), home: home) }
        XCTAssertTrue(temporary("/private/var/folders/x/T/AppTranslocation/ABC/d/MarkPeak.app"))
        XCTAssertTrue(temporary("/Users/someone/Downloads/MarkPeak.app"))
        XCTAssertFalse(temporary("/Applications/MarkPeak.app"))
        XCTAssertFalse(temporary("/Users/someone/Applications/MarkPeak.app"))
        XCTAssertFalse(temporary("/Users/someone/DownloadsOld/MarkPeak.app"))
        XCTAssertFalse(temporary("/Volumes/没有这个卷/MarkPeak.app"))
    }

    func testInstallCopiesWithoutQuarantineAndNeverOverwrites() throws {
        let source = folder.appendingPathComponent("Downloads/MarkPeak.app"), target = folder.appendingPathComponent("Applications/MarkPeak.app")
        for path in [source.appendingPathComponent("Contents"), target.deletingLastPathComponent()] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let file = source.appendingPathComponent("Contents/a.txt")
        try Data("1".utf8).write(to: file)
        for path in [source.path, file.path] { XCTAssertEqual(setxattr(path, "com.apple.quarantine", "0083;0;x;", 9, 0, 0), 0) }
        struct Refused: Error {}
        XCTAssertThrowsError(try InstallLocation.install(source, to: target) { _ in throw Refused() })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path), [])
        try InstallLocation.install(source, to: target) { XCTAssertEqual($0.pathExtension, "app") }
        for path in [target.path, target.appendingPathComponent("Contents/a.txt").path] { XCTAssertEqual(getxattr(path, "com.apple.quarantine", nil, 0, 0, 0), -1) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        try Data("2".utf8).write(to: file)
        XCTAssertThrowsError(try InstallLocation.install(source, to: target) { _ in })
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Contents/a.txt"), encoding: .utf8), "1")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.deletingLastPathComponent().path), ["MarkPeak.app"])
    }

    // MARK: 文件类型

    /// 「设为默认」按类型生效，一个类型带着无关后缀就会连带接管
    func testDefaultGroupsDoNotDragOtherExtensionsAlong() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let info = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Resources/Info.plist")))
        var owner: [String: String] = [:], tags: [String: [String]] = [:]
        for type in try XCTUnwrap(info["UTImportedTypeDeclarations"] as? [[String: Any]]) {
            let id = try XCTUnwrap(type["UTTypeIdentifier"] as? String), tag = try XCTUnwrap(type["UTTypeTagSpecification"] as? [String: Any])
            tags[id] = tag["public.filename-extension"] as? [String]
            for ext in tags[id] ?? [] { XCTAssertNil(owner.updateValue(id, forKey: ext), "\(ext) 声明了两次") }
            // 邮件和表单也用这个类型，不能当成网页归档
            XCTAssertFalse((tag["public.mime-type"] as? [String] ?? []).contains("multipart/related"))
        }
        XCTAssertEqual(owner["toml"].flatMap { tags[$0] }, ["toml"])
        XCTAssertEqual(owner["ini"].flatMap { tags[$0] }, ["ini"])
        for ext in ["txt", "json", "yaml", "xml", "log"] { XCTAssertNil(owner[ext]) }
        for ext in ["diff", "patch", "entitlements", "pbxproj"] { XCTAssertNil(owner[ext], "\(ext) 由系统或 Xcode 声明") }
        // 1.9.0 用过的标识不能再出现，已被一并接管的后缀才会放开
        XCTAssertNil(tags["com.conlin.anypeak.config"])
        for ext in ["rs", "go", "sql", "vue", "conf", "env"] { XCTAssertEqual(owner[ext], "com.conlin.anypeak.source") }
        let documents = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]]).flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        XCTAssertTrue(documents.contains("com.conlin.anypeak.source"))
        XCTAssertFalse(documents.contains("com.conlin.anypeak.config"))
    }
}
