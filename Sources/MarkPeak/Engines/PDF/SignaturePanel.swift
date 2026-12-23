import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 工具条「签名」弹出的面板：选一个常用签名放到页面上，或新建
struct SignaturePanel: View {
    @ObservedObject var session: PDFSession
    @ObservedObject var store: SignatureStore = .shared
    @Binding var isShown: Bool
    @Binding var adding: SignatureAdding?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.items.isEmpty ? "手写一个签名，或导入签名照、印章照" : "点击放到当前页").font(.system(size: 12)).foregroundStyle(.secondary)
            if !store.items.isEmpty {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.fixed(144), spacing: 10), GridItem(.fixed(144))], spacing: 10) {
                        ForEach(store.items, id: \.self) { url in
                            SignatureCell(url: url, delete: { store.remove(url) }) {
                                isShown = false
                                session.place(url)
                            }
                        }
                    }
                }
                .frame(height: min(3, ceil(CGFloat(store.items.count) / 2)) * 82 - 10)
            }
            HStack(spacing: 8) {
                Button("手写签名…") {
                    isShown = false
                    adding = .drawing
                }
                Button("导入图片…") {
                    isShown = false
                    choose()
                }
            }
        }
        .frame(width: 298, alignment: .leading)
        .padding(16)
    }

    private func choose() {
        guard let window = session.shell.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.message = "选择签名照或印章照"
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            if let image = SignatureImage.load(url) { adding = .image(image) } else { session.flash("这张图片无法读取") }
        }
    }
}

enum SignatureAdding: Identifiable {
    case drawing, image(CGImage)
    var id: Int { if case .drawing = self { return 0 } else { return 1 } }
}

/// 新建签名的窗口，保存后直接放到当前页
struct SignatureSheet: View {
    let adding: SignatureAdding
    let session: PDFSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch adding {
            case .drawing: SignaturePad(save: save) { dismiss() }
            case .image(let image): SignatureImport(image: image, save: save) { dismiss() }
            }
        }
        .padding(20)
    }

    private func save(_ data: Data, _ ext: String) {
        dismiss()
        do { session.place(try SignatureStore.shared.add(data, ext: ext)) } catch { session.shell.present(error) }
    }
}

private struct SignatureCell: View {
    let url: URL
    let delete: () -> Void
    let choose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            Group {
                if let image = NSImage(contentsOf: url) { Image(nsImage: image).resizable().scaledToFit() } else { Image(systemName: "questionmark") }
            }
            .padding(8)
            .frame(width: 144, height: 72)
            // 签名多为黑色，深色模式下也用浅底
            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(hovering ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: hovering ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand, hovering: $hovering)
        .overlay(alignment: .topTrailing) {
            if hovering {
                Button(action: delete) { Image(systemName: "xmark.circle.fill").font(.system(size: 14)).symbolRenderingMode(.palette).foregroundStyle(.white, .gray) }
                    .buttonStyle(.plain).padding(4).accessibilityLabel("删除这个签名")
            }
        }
        .contextMenu { Button("删除这个签名", role: .destructive, action: delete) }
        .accessibilityLabel("签名")
    }
}

// MARK: 手写

@MainActor
final class SignatureInk: ObservableObject {
    @Published var strokes: [InkStroke] = []
    @Published var color = colors[0]
    @Published var varies = UserDefaults.standard.object(forKey: "signatureVaries") as? Bool ?? true { didSet { UserDefaults.standard.set(varies, forKey: "signatureVaries") } }
    /// 手指直接在触控板上写
    @Published var usesTrackpad = false
    static let width: CGFloat = 4.5
    static let colors = [NSColor(srgbRed: 0.07, green: 0.08, blue: 0.11, alpha: 1), NSColor(srgbRed: 0.08, green: 0.22, blue: 0.62, alpha: 1), NSColor(srgbRed: 0.78, green: 0.1, blue: 0.1, alpha: 1)]

    func begin(_ point: CGPoint, _ time: TimeInterval) { strokes.append(InkStroke(points: [.init(place: point, time: time)])) }
    func extend(_ point: CGPoint, _ time: TimeInterval) {
        guard !strokes.isEmpty else { return }
        strokes[strokes.count - 1].points.append(.init(place: point, time: time))
    }
    var path: CGPath { Ink.path(strokes, width: Self.width, varies: varies) }
    var data: Data? { strokes.isEmpty ? nil : Ink.pdf(path, color: color.cgColor) }
}

struct SignaturePad: View {
    let save: (Data, String) -> Void
    let cancel: () -> Void
    @StateObject private var ink = SignatureInk()

    var body: some View {
        VStack(spacing: 12) {
            InkCanvas(ink: ink)
                .frame(width: 480, height: 200)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ink.usesTrackpad ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: ink.usesTrackpad ? 2 : 1))
                .overlay {
                    if ink.strokes.isEmpty {
                        Text(ink.usesTrackpad ? "手指直接在触控板上写，写完按任意键或点按" : "在这里按住书写")
                            .font(.system(size: 13)).foregroundStyle(Color.black.opacity(0.35)).allowsHitTesting(false)
                    }
                }
            HStack(spacing: 8) {
                ForEach(SignatureInk.colors, id: \.self) { color in
                    Button { ink.color = color } label: {
                        Circle().fill(Color(nsColor: color)).frame(width: 16, height: 16).padding(3)
                            .overlay(Circle().strokeBorder(ink.color == color ? Color.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain).pointingHandCursor().accessibilityLabel("颜色")
                }
                Toggle("随笔速变粗细", isOn: $ink.varies).toggleStyle(.checkbox).font(.system(size: 12)).padding(.leading, 6)
                Spacer()
                ViewerTool("hand.draw", "用手指在触控板上写", active: ink.usesTrackpad) { ink.usesTrackpad.toggle() }
                ViewerTool("arrow.uturn.backward", "撤销一笔", disabled: ink.strokes.isEmpty) { ink.strokes.removeLast() }
                ViewerTool("eraser", "全部清除", disabled: ink.strokes.isEmpty) { ink.strokes = [] }
            }
            HStack {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("保存并使用") { if let data = ink.data { save(data, "pdf") } }.keyboardShortcut(.defaultAction).disabled(ink.strokes.isEmpty)
            }
        }
        .frame(width: 480)
    }
}

private struct InkCanvas: NSViewRepresentable {
    @ObservedObject var ink: SignatureInk
    func makeNSView(context: Context) -> InkView { InkView(ink) }
    func updateNSView(_ view: InkView, context: Context) {
        view.setTrackpad(ink.usesTrackpad)
        view.needsDisplay = true
    }
    static func dismantleNSView(_ view: InkView, coordinator: ()) { view.setTrackpad(false) }
}

final class InkView: NSView {
    private let ink: SignatureInk
    private var tracking = false
    private var finger: (any NSObjectProtocol)?

    init(_ ink: SignatureInk) {
        self.ink = ink
        super.init(frame: .zero)
        allowedTouchTypes = [.indirect]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.addPath(ink.path)
        context.setFillColor(ink.color.cgColor)
        context.fillPath()
    }

    private func place(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    override func mouseDown(with event: NSEvent) { if tracking { stopTrackpad() } else { ink.begin(place(event), event.timestamp) } }
    override func mouseDragged(with event: NSEvent) { if !tracking { ink.extend(place(event), event.timestamp) } }

    // MARK: 触控板直接书写：触控板的范围对应整个书写区，期间光标停住并隐藏

    func setTrackpad(_ on: Bool) {
        guard on != tracking, !on || window != nil else { return }
        tracking = on
        finger = nil
        if on, let window, let screen = NSScreen.screens.first {
            window.makeFirstResponder(self)
            // 触摸事件发给光标所在的视图，先把光标放到书写区中间
            let middle = window.convertPoint(toScreen: convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil))
            CGWarpMouseCursorPosition(CGPoint(x: middle.x, y: screen.frame.maxY - middle.y))
            NSCursor.hide()
        } else { NSCursor.unhide() }
        CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1)
        // 切到别的应用或窗口时必须放开光标
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
            if on { NotificationCenter.default.addObserver(self, selector: #selector(stopTrackpad), name: name, object: name == NSWindow.didResignKeyNotification ? window : nil) } else { NotificationCenter.default.removeObserver(self, name: name, object: nil) }
        }
    }

    @objc private func stopTrackpad() { ink.usesTrackpad = false; setTrackpad(false) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { setTrackpad(false) }
    }

    override func resignFirstResponder() -> Bool {
        if tracking { stopTrackpad() }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) { if tracking { stopTrackpad() } else { super.keyDown(with: event) } }

    private func spot(_ touch: NSTouch) -> CGPoint { CGPoint(x: touch.normalizedPosition.x * bounds.width, y: touch.normalizedPosition.y * bounds.height) }

    override func touchesBegan(with event: NSEvent) {
        // 只跟第一根手指，手掌碰到不算
        guard tracking, finger == nil, let touch = event.touches(matching: .began, in: self).first else { return }
        finger = touch.identity
        ink.begin(spot(touch), event.timestamp)
    }
    override func touchesMoved(with event: NSEvent) {
        guard tracking, let finger, let touch = event.touches(matching: .moved, in: self).first(where: { $0.identity.isEqual(finger) }) else { return }
        ink.extend(spot(touch), event.timestamp)
    }
    override func touchesEnded(with event: NSEvent) { lift(event, .ended) }
    override func touchesCancelled(with event: NSEvent) { lift(event, .cancelled) }
    private func lift(_ event: NSEvent, _ phase: NSTouch.Phase) {
        guard let finger, event.touches(matching: phase, in: self).contains(where: { $0.identity.isEqual(finger) }) else { return }
        self.finger = nil
    }
}

// MARK: 导入

struct SignatureImport: View {
    let image: CGImage
    let save: (Data, String) -> Void
    let cancel: () -> Void
    @State private var removesPaper = true
    @State private var strength = 0.35
    @State private var result: CGImage?
    @State private var isEmpty = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                Checkerboard()
                if let result { Image(decorative: result, scale: 1).resizable().scaledToFit().padding(12) }
                if isEmpty { Text("没有留下内容，把强度调低一些").font(.system(size: 12)).foregroundStyle(Color.black.opacity(0.6)) }
            }
            .frame(width: 400, height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 10) {
                Toggle("去掉白底", isOn: $removesPaper).toggleStyle(.checkbox)
                Slider(value: $strength, in: 0...1) { Text("强度") }.frame(width: 190).disabled(!removesPaper)
            }
            .font(.system(size: 12))
            HStack {
                Spacer()
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Button("保存并使用") { if let data = result.flatMap(SignatureImage.png) { save(data, "png") } }.keyboardShortcut(.defaultAction).disabled(result == nil)
            }
        }
        .frame(width: 400)
        .task(id: removesPaper ? strength : -1) {
            // 拖动滑块时只算最后一次
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            let source = image, strength = removesPaper ? strength : nil
            let output = await Task.detached { strength.map { SignatureImage.removingPaper(source, strength: $0) } ?? source }.value
            guard !Task.isCancelled else { return }
            result = output
            isEmpty = output == nil
        }
    }
}

/// 透明部分的棋盘格
private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            for row in 0...Int(size.height / 10) {
                for column in 0...Int(size.width / 10) where (row + column) % 2 == 0 {
                    context.fill(Path(CGRect(x: column * 10, y: row * 10, width: 10, height: 10)), with: .color(Color(white: 0.92)))
                }
            }
        }
    }
}
