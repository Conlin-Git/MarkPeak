import AppKit
import WebKit

/// 显示外部文件用的网页视图：不联网、不留缓存，链接交给系统浏览器
@MainActor
enum OfflineWebView {
    private static var rules: WKContentRuleList?
    // 规则的正则不支持 | ，每种协议单独一条，否则整份规则编译失败、等于没拦
    private static let block = "[" + ["https?", "wss?", "ftp"].map { #"{"trigger":{"url-filter":"^\#($0)://"},"action":{"type":"block"}}"# }.joined(separator: ",") + "]"

    /// 规则真的生效了。编译失败时只剩页面自带的安全策略，测试要能发现
    static var isBlocking: Bool { rules != nil }

    /// 编译一次，之后直接复用
    static func prepare() async {
        guard rules == nil else { return }
        rules = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "anypeak-offline", encodedContentRuleList: block)
    }

    static func make(handler: FileSchemeHandler, scripts: Bool = true, setup: (WKWebViewConfiguration) -> Void = { _ in }) async -> WKWebView {
        await prepare()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(handler, forURLScheme: FileSchemeHandler.scheme)
        configuration.defaultWebpagePreferences.allowsContentJavaScript = scripts
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        if let rules { configuration.userContentController.add(rules) }
        setup(configuration)
        return DropAwareWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    }
}

/// 重型网页（Office、电子书）在后台闲置时释放内容，切回来再重建
@MainActor
protocol Suspendable: AnyObject {
    var hostWindow: NSWindow? { get }
    /// 有未保存的修改或正在处理时返回 false
    var canSuspend: Bool { get }
    var isSuspended: Bool { get }
    /// 先记下滚动位置等状态，再放掉网页
    func suspend()
    func resume()
}

@MainActor
final class WebViewPool {
    static let shared = WebViewPool()
    /// 后台闲置多久后释放，以及同时保留多少个后台页面
    nonisolated static let idle: TimeInterval = 180
    nonisolated static let keep = 4
    private struct Entry { weak var item: (any Suspendable)?; var seen: Date }
    private var entries: [Entry] = []
    private var timer: Timer?
    private var pressure: DispatchSourceMemoryPressure?

    func add(_ item: any Suspendable) {
        entries.append(Entry(item: item, seen: Date()))
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 20, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.sweep() } }
        timer.tolerance = 8
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { WebViewPool.shared.wake() } }
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated { WebViewPool.shared.wake() } }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { WebViewPool.shared.sweep(limit: 0, idle: 0) } }
        source.resume()
        pressure = source
    }

    private static func visible(_ item: any Suspendable) -> Bool {
        guard let window = item.hostWindow else { return false }
        return window.isKeyWindow || (window.tabGroup?.selectedWindow ?? window) === window && window.occlusionState.contains(.visible)
    }

    func wake() {
        for index in entries.indices {
            guard let item = entries[index].item, Self.visible(item) else { continue }
            entries[index].seen = Date()
            if item.isSuspended { item.resume() }
        }
    }

    func sweep(limit: Int = WebViewPool.keep, idle: TimeInterval = WebViewPool.idle, now: Date = Date()) {
        entries.removeAll { $0.item == nil }
        wake()
        let background = entries.filter { entry in entry.item.map { !Self.visible($0) && !$0.isSuspended && $0.canSuspend } == true }.sorted { $0.seen > $1.seen }
        for (index, entry) in background.enumerated() where index >= limit || now.timeIntervalSince(entry.seen) >= idle { entry.item?.suspend() }
    }
}
