import AppKit

/// 图片区域：普通图片、SVG 和裁切共用一块位置，按键也在这里接收
@MainActor
final class ImageStage: NSView {
    let canvas = ImageCanvas()
    private(set) var vector: VectorView?
    private(set) var crop: CropStage?
    private(set) var player: LivePlayer?
    var onKey: ((NSEvent) -> Bool)?
    var onUndo: ((_ redo: Bool) -> Void)?
    var onVisibility: (() -> Void)?
    var onScreen: (() -> Void)?
    var onClose: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        fill(canvas)
        canvas.picture.onPress = { [weak self] in self?.focus() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) 未使用") }

    private func fill(_ view: NSView) {
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
    }

    func show(vector view: VectorView?) {
        vector?.removeFromSuperview()
        vector = view
        canvas.isHidden = view != nil
        view?.onPress = { [weak self] in self?.focus() }
        view.map(fill)
    }
    func show(crop view: CropStage?) {
        crop?.removeFromSuperview()
        crop = view
        canvas.isHidden = view != nil || vector != nil
        view.map(fill)
        focus()
    }
    func show(player view: LivePlayer?) {
        player?.removeFromSuperview()
        player = view
        guard let view else { return }
        view.frame = canvas.picture.bounds
        view.autoresizingMask = [.width, .height]
        canvas.picture.addSubview(view)
    }

    // MARK: 按键

    func focus() { window?.makeFirstResponder(self) }
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
    @objc func undo(_ sender: Any?) { onUndo?(false) }
    @objc func redo(_ sender: Any?) { onUndo?(true) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(visibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(screenChanged), name: NSWindow.didChangeScreenNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: window)
        onScreen?()
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, window.firstResponder == nil || window.firstResponder === window else { return }
            self.focus()
        }
    }
    @objc private func visibilityChanged() { onVisibility?() }
    @objc private func screenChanged() { onScreen?() }
    @objc private func windowClosed() { onClose?() }
}
