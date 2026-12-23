import AppKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import MarkPeak

final class CompareTests: XCTestCase {
    /// 左右两侧还原出来必须和原文一致，相同行必须真的相同
    private func check(_ a: String, _ b: String, file: StaticString = #filePath, line: UInt = #line) -> [TextDiff.Row] {
        let rows = TextDiff.rows(a, b)
        func lines(_ text: String) -> [String] { var all = text.components(separatedBy: "\n"); if all.last == "" { all.removeLast() }; return all }
        XCTAssertEqual(rows.compactMap(\.left?.text), lines(a), file: file, line: line)
        XCTAssertEqual(rows.compactMap(\.right?.text), lines(b), file: file, line: line)
        XCTAssertEqual(rows.compactMap(\.left?.number), Array(1...max(1, lines(a).count)).prefix(lines(a).count).map { $0 }, file: file, line: line)
        for row in rows where !row.changed { XCTAssertEqual(row.left?.text, row.right?.text, file: file, line: line) }
        return rows
    }

    func testRowsAndInlineChanges() {
        let rows = check("一\n二 旧 word\n三\n四\n", "一\n二 新 word\n三\n新增\n四\n")
        XCTAssertEqual(rows.map(\.changed), [false, true, false, true, false])
        XCTAssertEqual(rows[1].left?.changes, [2..<3])
        XCTAssertEqual(rows[1].right?.changes, [2..<3])
        XCTAssertNil(rows[3].left)
        XCTAssertEqual(CompareView.starts(rows), [1, 3])
        XCTAssertEqual(CompareView.focused(rows, context: 0).count, 2)
        XCTAssertTrue(check("", "").isEmpty)
        XCTAssertEqual(check("", "a").count, 1)
        XCTAssertFalse(check("a\r\nb\r\n".replacingOccurrences(of: "\r\n", with: "\n"), "a\nb\n").contains(where: \.changed))
        // 整行都不同时不逐字标记；表情按 UTF-16 计位置
        XCTAssertEqual(TextDiff.inline("完全", "不同").0, [])
        XCTAssertEqual(TextDiff.inline("👍好的a", "👍坏的a").0, [2..<3])
    }

    func testRandomEditsAreConsistent() {
        var seed: UInt64 = 7
        func random(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
        for _ in 0..<120 {
            var a = (0..<random(60)).map { _ in ["甲", "乙", "丙 丁", "", "a b c"][random(5)] + "\(random(6))" }
            let before = a.joined(separator: "\n")
            for _ in 0..<random(8) where !a.isEmpty { switch random(3) { case 0: a.remove(at: random(a.count)); case 1: a.insert("新 \(random(9))", at: random(a.count)); default: a[random(a.count)] += "改" } }
            _ = check(before, a.joined(separator: "\n"))
        }
    }

    func testLongFilesStayFast() {
        let a = (0..<40_000).map { "行 \($0) 内容 \($0 * 7 % 1_000)" }
        var b = a
        for i in stride(from: 100, to: b.count, by: 173) { b[i] = "改过 \(i)" }
        b.removeSubrange(5_000..<5_200)
        b.insert(contentsOf: (0..<300).map { "插入 \($0)" }, at: 20_000)
        let clock = ContinuousClock()
        var rows: [TextDiff.Row] = []
        let time = clock.measure { rows = TextDiff.rows(a.joined(separator: "\n"), b.joined(separator: "\n")) }
        XCTAssertGreaterThan(rows.filter { !$0.changed }.count, 39_000)
        XCTAssertLessThan(time, .seconds(6))
        let other = clock.measure { _ = TextDiff.rows(a.joined(separator: "\n"), (0..<40_000).map { "完全不同 \($0 % 50)" }.joined(separator: "\n")) }
        XCTAssertLessThan(other, .seconds(6))
        print("对比 \(time) 全不同 \(other)")
    }

    func testComparableText() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compare-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func write(_ name: String, _ data: Data) throws -> URL { let url = folder.appendingPathComponent(name); try data.write(to: url); return url }
        XCTAssertEqual(try CompareSource.text(write("a.json", Data("{\"a\":1}".utf8))), "{\n  \"a\": 1\n}")
        XCTAssertEqual(try CompareSource.text(write("a.json", Data("{\"a\":1}".utf8)), normalizesJSON: false), "{\"a\":1}")
        XCTAssertEqual(try CompareSource.text(write("a.docx", WorkspaceTests.docx(["合同第一条", "第二条"]))), "合同第一条\n第二条")
        XCTAssertTrue(try XCTUnwrap(CompareSource.text(write("a.pdf", WorkspaceTests.pdf(["甲方"])))).contains("甲方"))
        XCTAssertNil(try CompareSource.text(write("a.zip", Data([0x50, 0x4B, 3, 4]))))
    }

    func testClipboardContentIsRecognised() throws {
        typealias Clip = ClipboardPreview
        XCTAssertEqual(Clip.classify(" {\"a\":[1,2]} "), .text("{\n  \"a\": [\n    1,\n    2\n  ]\n}\n", .json))
        XCTAssertEqual(Clip.classify("# 标题\n\n正文"), .text("# 标题\n\n正文", .markdownText))
        XCTAssertEqual(Clip.classify("- 甲\n- 乙"), .text("- 甲\n- 乙", .markdownText))
        XCTAssertEqual(Clip.classify("就是一句话"), .text("就是一句话", .plainText))
        XCTAssertEqual(Clip.classify("<!DOCTYPE html><p>x</p>"), .text("<!DOCTYPE html><p>x</p>", .html))
        XCTAssertEqual(Clip.classify("[不是 json"), .text("[不是 json", .plainText))
        let png = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .png, properties: [:]))
        XCTAssertEqual(Clip.classify(png.base64EncodedString()), .file(png, "png"))
        XCTAssertEqual(Clip.classify("data:image/png;base64," + png.base64EncodedString(options: .lineLength64Characters)), .file(png, "png"))
        XCTAssertEqual(Clip.classify(Data("{\"名\":\"值\",\"n\":[1]}".utf8).base64EncodedString()), .text("{\n  \"名\": \"值\",\n  \"n\": [\n    1\n  ]\n}\n", .json))
        // 普通单词和标识不能误当成 Base64
        for text in ["internationalization1234", "abcdefghijklmnopqrstuvwxyz", "deadbeefdeadbeefdeadbeefdeadbeef", "HelloWorld"] { XCTAssertEqual(Clip.classify(text), .text(text, .plainText), text) }
    }

    func testClipboardReadsImagesAndFiles() throws {
        let board = NSPasteboard(name: .init("anypeak-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        XCTAssertNil(ClipboardPreview.read(board))
        board.writeObjects([URL(fileURLWithPath: "/etc/hosts") as NSURL])
        XCTAssertEqual(ClipboardPreview.read(board), .existing([URL(fileURLWithPath: "/etc/hosts")]))
        board.clearContents()
        board.setData(Data([1, 2, 3]), forType: .png)
        board.setString("https://example.com/a.png", forType: .string)
        XCTAssertEqual(ClipboardPreview.read(board), .file(Data([1, 2, 3]), "png"))
    }

    @MainActor func testDefaultAppGroupsCoverRealTypes() {
        for group in DefaultApps.groups { XCTAssertFalse(group.types.isEmpty, group.title) }
        XCTAssertEqual(Set(DefaultApps.groups.flatMap(\.types)).count, DefaultApps.groups.flatMap(\.types).count)
        XCTAssertFalse(DefaultApps.groups.flatMap(\.types).contains(.data))
    }

    @MainActor func testDropZones() {
        XCTAssertEqual(FileDrop.zone(x: 100, width: 800, canCompare: true), .open)
        XCTAssertEqual(FileDrop.zone(x: 500, width: 800, canCompare: true), .compare)
        XCTAssertEqual(FileDrop.zone(x: 500, width: 800, canCompare: false), .open)
        XCTAssertTrue(WorkspaceShell<Text>.sidebarFits(window: 700, sidebar: 230))
        XCTAssertFalse(WorkspaceShell<Text>.sidebarFits(window: 600, sidebar: 230))
    }
}

/// 改名只改给人看的名称，更新和授权依赖的标识必须保持不变
final class BrandTests: XCTestCase {
    func testIdentityIsKeptWhileTheVisibleNameChanges() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let info = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Resources/Info.plist")))
        for (key, value) in ["CFBundleIdentifier": "com.conlin.MarkPeak", "CFBundleExecutable": "MarkPeak", "MarkPeakUpdateRepository": "Conlin-Git/MarkPeak", "SUPublicEDKey": "5Z0Rlpaauw6OpEE3aRBM8fYilyAznqOa2kVOOoFatxI="] {
            XCTAssertEqual(info[key] as? String, value, key)
        }
        XCTAssertEqual(info["CFBundleName"] as? String, AppBrand.displayName)
        // 访达只有在基础名和文件名（MarkPeak.app）一致时才改用本地化名称
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, AppBrand.packageName)
        for language in ["zh_CN", "en"] {
            let strings = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Resources/\(language).lproj/InfoPlist.strings")))
            XCTAssertEqual(strings["CFBundleDisplayName"] as? String, AppBrand.displayName)
        }
        let conf = try String(contentsOf: root.appendingPathComponent("scripts/release.conf"), encoding: .utf8)
        for line in ["name=\"MarkPeak\"", "bundle_id=\"com.conlin.MarkPeak\"", "zip=\"MarkPeak-VERSION.zip\"", "identity=\"20D8CBE83A71204EFEEC8D1BD1687EFA23B424BE\""] { XCTAssertTrue(conf.contains(line), line) }
    }

    /// 声明能打开的类型都要有引擎接手
    func testDocumentTypesInPlistMatchTheRouter() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let info = try XCTUnwrap(NSDictionary(contentsOf: root.appendingPathComponent("Resources/Info.plist")))
        let types = try XCTUnwrap(info["CFBundleDocumentTypes"] as? [[String: Any]])
        XCTAssertEqual(types.first?["LSHandlerRank"] as? String, "Default")
        // 其他格式不主动抢默认打开方式
        for type in types.dropFirst() { XCTAssertTrue(["Alternate", "None"].contains(type["LSHandlerRank"] as? String), "\(type)") }
        let asset = Set(UniversalAssetDocument.readableContentTypes), text = Set(EditableTextDocument.textTypes)
        XCTAssertTrue(asset.isDisjoint(with: text))
        for type in asset { for broad in [UTType.text, .plainText, .sourceCode, .json, .html] { XCTAssertFalse(broad.conforms(to: type), "\(type) 会盖住 \(broad)") } }
    }
}

/// 用假的拖放信息走一遍网页视图的拖放入口
@MainActor
final class DropTests: XCTestCase {
    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        let draggingLocation: NSPoint
        var draggingDestinationWindow: NSWindow?
        init(_ board: NSPasteboard, at point: NSPoint, in window: NSWindow) { (draggingPasteboard, draggingLocation, draggingDestinationWindow) = (board, point, window) }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    func testMarkdownWindowOffersCompareButKeepsPictures() throws {
        _ = NSApplication.shared
        let session = MarkdownSession(templateURL: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
        session.webView.frame = window.contentView!.bounds
        window.contentView!.addSubview(session.webView)
        (session.shell.window, session.shell.isOuter, session.shell.fileURL) = (window, true, URL(fileURLWithPath: "/tmp/a.md"))
        let board = NSPasteboard(name: .init("anypeak-drop-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        func drag(_ name: String, x: CGFloat) -> Drag {
            board.clearContents()
            board.writeObjects([URL(fileURLWithPath: "/tmp/" + name) as NSURL])
            return Drag(board, at: NSPoint(x: x, y: 200), in: window)
        }
        XCTAssertEqual(session.webView.draggingEntered(drag("b.md", x: 700)), .copy)
        XCTAssertEqual(session.shell.dropZone, .compare)
        XCTAssertEqual(session.webView.draggingUpdated(drag("b.md", x: 100)), .copy)
        XCTAssertEqual(session.shell.dropZone, .open)
        session.webView.draggingExited(nil)
        XCTAssertNil(session.shell.dropZone)
        // 编辑时图片仍插入正文；预览时可以拿来打开
        session.mode = .edit
        _ = session.webView.draggingEntered(drag("c.png", x: 700))
        XCTAssertNil(session.shell.dropZone)
        session.mode = .preview
        XCTAssertEqual(session.webView.draggingEntered(drag("c.png", x: 700)), .copy)
        XCTAssertEqual(session.shell.dropZone, .compare)
    }
}
