import AppKit
import SwiftUI
import XCTest
@testable import MarkPeak

@MainActor
final class FolderMarqueeTests: XCTestCase {
    private let files = (0..<50).map { URL(fileURLWithPath: "/sample/\($0).jpg") }

    func testReverseDragAndSearchMatches() {
        let a = files[0], b = files[1], c = files[2]
        let drag = FolderMarquee(rows: [a, nil, b, b, b, c], start: .init(x: 190, y: 90), original: .init(), modifiers: [])
        func selected(_ x: CGFloat, _ y: CGFloat) -> [URL] {
            drag.selection(in: drag.range(to: .init(x: x, y: y), width: 220)).marked
        }
        XCTAssertEqual(selected(10, 6), [a, b])
        XCTAssertEqual(selected(190, 25), [b])
        XCTAssertEqual(selected(300, 160), [b, c])
        XCTAssertEqual(selected(-40, 111), [b])
        let blank = FolderMarquee(rows: [a, b], start: .init(x: 10, y: 350), original: .init(), modifiers: [])
        XCTAssertTrue(blank.selection(in: blank.range(to: .init(x: 160, y: 250), width: 220)).marked.isEmpty)
        XCTAssertEqual(blank.selection(in: blank.range(to: .init(x: 160, y: 30), width: 220)).marked, [b])
    }

    func testModifiersAlwaysUseOriginalSelection() {
        var initial = FolderSelection()
        initial.toggle(files[4])
        initial.toggle(files[1])
        let rows = [files[0], files[1], files[1], files[2], files[3], files[4]]
        func selection(_ flags: NSEvent.ModifierFlags, _ range: Range<Int>) -> FolderSelection {
            FolderMarquee(rows: rows, start: .zero, original: initial, modifiers: flags).selection(in: range)
        }
        XCTAssertEqual(selection([], 1..<4).marked, [files[1], files[2]])
        XCTAssertEqual(selection(.shift, 1..<4).marked, [files[4], files[1], files[2]])
        let toggled = selection(.command, 1..<4)
        XCTAssertEqual(toggled.marked, [files[4], files[2]])
        XCTAssertEqual(toggled.ordered(in: files), [files[2], files[4]])
        XCTAssertEqual(selection(.command, 1..<1).marked, initial.marked)
        XCTAssertEqual(selection(.command, 1..<3).marked, [files[4]])
    }

    @MainActor private final class Model: ObservableObject {
        @Published var selection = FolderSelection()
        let drag = FolderDrag()
        var opened = [Int]()
    }

    private struct ListHost: View {
        @ObservedObject var model: Model
        let files: [URL]
        var body: some View {
            FolderDragList(drag: model.drag, selection: $model.selection, enabled: true, rows: { files }) {
                ForEach(files.indices, id: \.self) { index in
                    Button { model.opened.append(index) } label: {
                        Text(files[index].lastPathComponent)
                            .frame(maxWidth: .infinity)
                            .frame(height: FolderMarquee.rowHeight)
                            .background((model.drag.preview ?? model.selection).contains(files[index]) ? Color.blue : Color.clear)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu { Button("打开") {} }
                }
            }
        }
    }

    private func withList(_ count: Int, _ check: (Model, NSWindow) throws -> Void) throws {
        _ = NSApplication.shared
        let model = Model(), host = NSHostingView(rootView: ListHost(model: model, files: Array(files.prefix(count))))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 230, height: 280), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        settle(0.1)
        try check(model, window)
    }

    private func settle(_ seconds: Double = 0.035) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func send(_ window: NSWindow, _ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) {
        let point = NSPoint(x: x, y: window.contentView!.bounds.height - y)
        let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        window.sendEvent(event)
        settle()
    }

    func testMouseDragDoesNotOpenFileAndClickStillWorks() throws {
        try withList(8) { model, window in
            send(window, .leftMouseDown, 150, 36)
            send(window, .leftMouseDragged, 130, 62)
            send(window, .leftMouseDragged, 50, 112)
            XCTAssertNotNil(model.drag.frame)
            XCTAssertEqual(model.drag.preview?.marked, Array(files[1...4]))
            XCTAssertTrue(model.selection.marked.isEmpty)
            send(window, .leftMouseDragged, 110, 84)
            send(window, .leftMouseUp, 110, 84)
            XCTAssertNil(model.drag.frame)
            XCTAssertEqual(model.selection.marked, Array(files[1...3]))
            XCTAssertTrue(model.opened.isEmpty)
            send(window, .leftMouseDown, 172, 235)
            send(window, .leftMouseDragged, 36, 140)
            send(window, .leftMouseUp, 36, 140)
            XCTAssertEqual(model.selection.marked, Array(files[5...7]))
            send(window, .leftMouseDown, 100, 35)
            send(window, .leftMouseUp, 101, 36)
            XCTAssertEqual(model.opened, [1])
        }
    }

    func testEdgeScrollExtendsSelectionAndStopsOnRelease() throws {
        try withList(50) { model, window in
            send(window, .leftMouseDown, 146, 65)
            send(window, .leftMouseDragged, 62, 277)
            settle(0.3)
            let document = try XCTUnwrap(model.drag.document)
            XCTAssertGreaterThan(document.visibleRect.minY, 50)
            XCTAssertEqual(model.drag.preview?.marked.first, files[2])
            XCTAssertGreaterThan(model.drag.preview?.marked.count ?? 0, 10)
            send(window, .leftMouseUp, 62, 277)
            XCTAssertGreaterThan(model.selection.marked.count, 10)
            let y = document.visibleRect.minY
            settle(0.15)
            XCTAssertEqual(document.visibleRect.minY, y)
            XCTAssertNil(model.drag.frame)
            XCTAssertTrue(model.opened.isEmpty)
        }
    }

    func testDraggingUpInScrolledListUsesDocumentCoordinates() throws {
        try withList(50) { model, window in
            let document = try XCTUnwrap(model.drag.document)
            let scroll = try XCTUnwrap(document.enclosingScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 500))
            scroll.reflectScrolledClipView(scroll.contentView)
            settle()
            XCTAssertEqual(document.visibleRect.minY, 500, accuracy: 1)
            send(window, .leftMouseDown, 150, 190)
            send(window, .leftMouseDragged, 60, 88)
            XCTAssertEqual(model.drag.preview?.marked, Array(files[23...27]))
            send(window, .leftMouseDragged, 60, 2)
            settle(0.25)
            send(window, .leftMouseUp, 60, 2)
            XCTAssertLessThan(document.visibleRect.minY, 450)
            XCTAssertEqual(model.selection.marked.last, files[27])
            XCTAssertGreaterThan(model.selection.marked.count, 9)
            XCTAssertTrue(model.opened.isEmpty)
        }
    }

    func testSidebarKeepsViewportStableUntilMouseUp() throws {
        _ = NSApplication.shared
        let items = files.prefix(20).map { FolderFile(url: $0, path: $0.lastPathComponent) }
        let nodes = items.map { FolderNode(url: $0.url, name: $0.name) }
        let store = FolderStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)) { _ in
            FolderScanner.Result(nodes: nodes, files: items)
        }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let sidebar = FolderSidebar(store: store, browser: FolderBrowser(defaults: defaults), shell: ShellState(), fileURL: nil)
        let host = NSHostingView(rootView: sidebar.defaultAppStorage(defaults))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 240, height: 440), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.orderFront(nil)
        defer { window.close() }
        func findDocument(_ view: NSView) -> NSView? {
            if view is FolderDragDocument.Document { return view }
            return view.subviews.compactMap { findDocument($0) }.first
        }
        let deadline = Date().addingTimeInterval(2)
        while !store.loaded && Date() < deadline { settle() }
        settle(0.15)
        let document = try XCTUnwrap(findDocument(host))
        let height = document.visibleRect.height
        XCTAssertEqual(document.bounds.height, 509, accuracy: 1)
        let top = host.bounds.height - document.convert(.zero, to: nil).y
        send(window, .leftMouseDown, 80, top + 36)
        send(window, .leftMouseDragged, 143, top + height - 36)
        settle(0.15)
        XCTAssertEqual(document.visibleRect.height, height, accuracy: 1)
        XCTAssertEqual(document.visibleRect.minY, 0, accuracy: 1)
        send(window, .leftMouseUp, 143, top + height - 36)
        settle(0.1)
        XCTAssertLessThan(document.visibleRect.height, height - 10)
    }

    func testShortHorizontalDragAndCancelRestorePriorSelection() throws {
        try withList(20) { model, window in
            send(window, .leftMouseDown, 60, 36)
            send(window, .leftMouseDragged, 76, 36)
            send(window, .leftMouseUp, 76, 36)
            XCTAssertTrue(model.opened.isEmpty)
            XCTAssertEqual(model.selection.marked, [files[1]])
            send(window, .leftMouseDown, 63, 90)
            send(window, .leftMouseDragged, 164, 240)
            XCTAssertEqual(model.drag.preview?.marked, Array(files[3...9]))
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                        context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                        isARepeat: false, keyCode: 53))
            NSApp.sendEvent(escape)
            settle()
            XCTAssertNil(model.drag.preview)
            XCTAssertNil(model.drag.frame)
            send(window, .leftMouseDragged, 140, 260)
            send(window, .leftMouseUp, 140, 260)
            XCTAssertEqual(model.selection.marked, [files[1]])
            send(window, .leftMouseDown, 90, 102)
            send(window, .leftMouseDragged, 90, 72)
            send(window, .leftMouseUp, 90, 72)
            XCTAssertEqual(model.selection.marked, Array(files[2...4]))
        }
    }
}
