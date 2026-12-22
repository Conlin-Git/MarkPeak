import MarkPeakStyle
import XCTest
@testable import MarkPeak

/// 音羽按 Resources/OtohaSettings.json 画设置页，这里保证清单与代码一致。
@MainActor
final class HostedModeTests: XCTestCase {
    private func rows() throws -> [[String: Any]] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/OtohaSettings.json")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(manifest["schema"] as? Int, 1)
        let sections = try XCTUnwrap(manifest["pages"] as? [[String: Any]]).flatMap { $0["sections"] as? [[String: Any]] ?? [] }
        return sections.flatMap { $0["rows"] as? [[String: Any]] ?? [] }
    }
    private func defaults() -> UserDefaults {
        let name = "MarkPeakTests.\(UUID().uuidString)"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }

    func testManifestMatchesCode() throws {
        let rows = try rows()
        let byKey = Dictionary(uniqueKeysWithValues: rows.compactMap { row in (row["key"] as? String).map { ($0, row) } })
        func options(_ key: String) -> [String] { (byKey[key]?["options"] as? [[String: Any]] ?? []).compactMap { $0["value"] as? String } }
        func titles(_ key: String) -> [String] { (byKey[key]?["options"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String } }
        XCTAssertEqual(options("readingTheme"), ReadingTheme.allCases.map(\.rawValue))
        XCTAssertEqual(titles("readingTheme"), ReadingTheme.allCases.map(\.title))
        XCTAssertEqual(options("appearance"), AppearanceMode.allCases.map(\.rawValue))
        XCTAssertEqual(titles("appearance"), AppearanceMode.allCases.map(\.title))
        XCTAssertEqual(options("copyTheme"), CopyTheme.allCases.map(\.rawValue))
        XCTAssertEqual(titles("copyTheme"), CopyTheme.allCases.map(\.title))
        for (theme, option) in zip(ReadingTheme.allCases, byKey["readingTheme"]?["options"] as? [[String: Any]] ?? []) {
            for (name, palette) in [("light", theme.light), ("dark", theme.dark)] {
                XCTAssertEqual(option[name] as? [String], [palette.paper, palette.text, palette.accent].map { String(format: "#%06X", $0) }, theme.rawValue)
            }
        }
        for (key, range) in [("readingFontSize", ReadingStyle.fontSizes), ("readingLineHeight", ReadingStyle.lineHeights), ("readingWidth", ReadingStyle.widths)] {
            XCTAssertEqual(byKey[key]?["min"] as? Double, range.lowerBound, key)
            XCTAssertEqual(byKey[key]?["max"] as? Double, range.upperBound, key)
        }

        // 清单里的默认值写进偏好设置后，读出来要和什么都没存时一样
        let empty = defaults(), filled = defaults()
        for (key, row) in byKey { filled.set(try XCTUnwrap(row["default"], key), forKey: key) }
        XCTAssertEqual(ReadingStyle(defaults: filled), ReadingStyle(defaults: empty))
        let a = ReadingSettings(defaults: filled), b = ReadingSettings(defaults: empty)
        XCTAssertEqual([a.focusMode, a.typewriterMode, a.showsWordCount, a.restoresPosition], [b.focusMode, b.typewriterMode, b.showsWordCount, b.restoresPosition])
        XCTAssertEqual(a.copyTheme, b.copyTheme)
    }

    func testReloadFollowsHostWithoutWritingBack() {
        let store = defaults()
        let settings = ReadingSettings(defaults: store)
        store.set("nord", forKey: "readingTheme")
        store.set(20, forKey: "readingFontSize")
        store.set(true, forKey: "focusMode")
        store.set("ink", forKey: "copyTheme")
        settings.reload()
        XCTAssertEqual(settings.style.theme, .nord)
        XCTAssertEqual(settings.style.fontSize, 20)
        XCTAssertTrue(settings.focusMode)
        XCTAssertEqual(settings.copyTheme, .ink)
        // 「恢复默认」会删掉键。写回默认值的话，以后版本改了默认值就跟不上了
        store.removeObject(forKey: "readingFontSize")
        settings.reload()
        XCTAssertEqual(settings.style.fontSize, 16)
        XCTAssertNil(store.object(forKey: "readingFontSize"))
        XCTAssertNil(store.object(forKey: "readingWidth"))
        settings.style.width = 900
        XCTAssertEqual(store.double(forKey: "readingWidth"), 900, "应用里改的照常保存")
        ReadingSettings.theme = ReadingSettings.shared.style.theme
    }

    func testMenuMatchesStandaloneVersion() {
        let titles = HostedMode.shared.menu().items.map(\.title)
        for title in ["打开…", "新建", "新建简历", "外观", "设为 Markdown 默认打开方式", "设置…", "关于 MarkPeak", "退出 MarkPeak"] {
            XCTAssertTrue(titles.contains(title), title)
        }
        XCTAssertFalse(titles.contains { $0.contains("更新") || $0.contains("自启动") }, "由音羽管理")
    }

    func testIdleOnlyWithoutDocumentsAndWindows() {
        XCTAssertTrue(HostedMode.isIdle(documents: 0, windows: [], modal: false))
        XCTAssertFalse(HostedMode.isIdle(documents: 1, windows: [], modal: false))
        XCTAssertFalse(HostedMode.isIdle(documents: 0, windows: [], modal: true))
        let hidden = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        hidden.isReleasedWhenClosed = false
        XCTAssertTrue(HostedMode.isIdle(documents: 0, windows: [hidden], modal: false))
    }

    func testBridgeMessages() {
        XCTAssertEqual(OtohaBridge.launch(["MarkPeak", "--otoha-host"]), .menu)
        XCTAssertEqual(OtohaBridge.launch(["MarkPeak", "--otoha-host", "--otoha-settings"]), .settings)
        XCTAssertEqual(OtohaBridge.launch(["MarkPeak", "--otoha-host", "--otoha-background"]), .background)
        XCTAssertEqual(OtohaBridge.launch(["MarkPeak", "--otoha-host", "--otoha-action", "makeDefault"]), .action("makeDefault"))
        XCTAssertFalse(OtohaBridge.hosted)
        let bridge = OtohaBridge()
        var log = [String]()
        bridge.start(.init(settings: { log.append("settings") }, action: { log.append("action " + $0) }, changed: { log.append("changed " + $0) },
                           shortcut: { id, event in log.append("shortcut \(id) \(event?.keyCode ?? 0) \(event?.charactersIgnoringModifiers ?? "-")") },
                           recording: { log.append("recording \($0)") }, state: { [:] }))
        for text in [#"{"kind":"action","id":"a"}"#, #"{"kind":"changed","id":"zoom"}"#, #"{"kind":"recording","on":true}"#, #"{"kind":"recording","on":true}"#,
                     #"{"kind":"shortcut","id":"x","keyCode":18,"modifiers":1179648,"characters":"1"}"#, #"{"kind":"shortcut","id":"x"}"#,
                     #"{"kind":"unknown"}"#, "{}", "not json"] { bridge.receive(text) }
        XCTAssertEqual(log, ["action a", "changed zoom", "recording true", "recording false", "shortcut x 18 1", "shortcut x 0 -"])
    }

    /// 音羽按进程号发消息。2.1.x 的音羽只会发第一种，要一直能打开设置窗口
    func testMessagesArriveThroughTheSystem() {
        let bridge = OtohaBridge(), pid = ProcessInfo.processInfo.processIdentifier
        var log = [String](), reports = [String]()
        bridge.start(.init(settings: { log.append("settings") }, action: { _ in }, changed: { log.append($0) }, state: { ["notices": ["a": "b"]] }))
        let center = DistributedNotificationCenter.default()
        let token = center.addObserver(forName: .init("local.misaka.tools.state"), object: nil, queue: .main) { note in
            if let text = note.object as? String, text.contains("\"pid\":\(pid)") { reports.append(text) }
        }
        defer { center.removeObserver(token); center.removeObserver(bridge) }
        center.postNotificationName(.init("local.misaka.tools.preferences.\(pid)"), object: nil, userInfo: nil, deliverImmediately: true)
        center.postNotificationName(.init("local.misaka.tools.request.\(pid)"), object: #"{"kind":"changed","id":"zoom"}"#, userInfo: nil, deliverImmediately: true)
        center.postNotificationName(.init("local.misaka.tools.request.\(pid + 1)"), object: #"{"kind":"changed","id":"other"}"#, userInfo: nil, deliverImmediately: true)
        let end = Date().addingTimeInterval(3)
        while (log.count < 2 || reports.isEmpty) && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertEqual(log, ["settings", "zoom"])
        XCTAssertTrue(reports.last?.contains("\"notices\"") == true)
    }
}
