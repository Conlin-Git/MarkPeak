import AppKit
import SwiftUI

extension View {
    /// 悬停说明：停留片刻后显示在控件下方，在相邻控件之间移动时立即切换。末尾括号里的快捷键单独淡显。
    /// 系统的 help 要等一秒多，放在工具栏菜单上还经常不出现
    func hint(_ text: String) -> some View {
        background(HintArea(text: text)).accessibilityHint(text)
    }
}

private struct HintArea: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> HintView { HintView() }
    func updateNSView(_ view: HintView, context: Context) { view.text = text }
}

final class HintView: NSView {
    var text = "" {
        didSet { if text != oldValue { HintPanel.shared.refresh(self) } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true // 否则可见区域会算成整个窗口，移到哪里都触发
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { HintPanel.shared.enter(self) }
    override func mouseExited(with event: NSEvent) { HintPanel.shared.leave(self) }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { HintPanel.shared.leave(self) }
    }
}

@MainActor
final class HintPanel {
    static let shared = HintPanel()
    static let delay = 0.4

    private weak var owner: HintView?
    private var pending: DispatchWorkItem?
    private var hiddenAt = -Double.infinity
    private var monitor: Any?
    private let label = NSTextField(labelWithString: "")
    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        let box = NSVisualEffectView()
        box.material = .toolTip
        box.state = .active
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.masksToBounds = true
        box.addSubview(label)
        panel.contentView = box
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.setAccessibilityElement(false)
        return panel
    }()

    /// 正在显示的文字，没有显示时为 nil
    var visibleText: String? { owner != nil && panel.isVisible ? label.stringValue : nil }
    var frame: NSRect { panel.frame }

    func enter(_ view: HintView) {
        hide()
        guard !view.text.isEmpty else { return }
        owner = view
        // 点击、按键或滚动后不再显示
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { event in
            MainActor.assumeIsolated { HintPanel.shared.hide() }
            return event
        }
        let work = DispatchWorkItem { MainActor.assumeIsolated { HintPanel.shared.show() } }
        pending = work
        let recent = ProcessInfo.processInfo.systemUptime - hiddenAt < 0.3
        DispatchQueue.main.asyncAfter(deadline: .now() + (recent ? 0 : Self.delay), execute: work)
    }

    func leave(_ view: HintView) {
        if owner === view { hide() }
    }

    func refresh(_ view: HintView) {
        if owner === view, panel.isVisible { show() }
    }

    private func hide() {
        pending?.cancel()
        pending = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard owner != nil else { return }
        owner = nil
        guard panel.isVisible else { return }
        hiddenAt = ProcessInfo.processInfo.systemUptime
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func show() {
        guard let view = owner, let window = view.window, window.isVisible else { return }
        label.attributedStringValue = Self.styled(view.text)
        label.sizeToFit()
        let size = NSSize(width: ceil(label.frame.width) + 16, height: ceil(label.frame.height) + 10)
        label.setFrameOrigin(NSPoint(x: 8, y: 5))
        let anchor = window.convertToScreen(view.convert(view.visibleRect.intersection(view.bounds), to: nil))
        var origin = NSPoint(x: anchor.midX - size.width / 2, y: anchor.minY - size.height - 6)
        if let area = window.screen?.visibleFrame {
            origin.x = min(max(origin.x, area.minX + 4), area.maxX - size.width - 4)
            if origin.y < area.minY + 4 { origin.y = anchor.maxY + 6 }
        }
        panel.appearance = window.effectiveAppearance
        panel.level = window.level
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
    }

    /// 「名称（快捷键）」：快捷键淡显
    private static func styled(_ text: String) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 11.5)
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        guard text.hasSuffix("）"), let open = text.lastIndex(of: "（") else { return result }
        let name = String(text[..<open]), key = String(text[text.index(after: open)...].dropLast())
        result.setAttributedString(NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        result.append(NSAttributedString(string: "  " + key, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        return result
    }
}
