import WebKit
import XCTest
@testable import MarkPeak

/// 网页读取本机文件的通道
@MainActor
final class FileSchemeTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("anypeak-scheme-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// 代替网页发请求，记下收到的内容
    private final class Request: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var response: HTTPURLResponse?, data = Data(), finished = false, failure: Error?
        var onResponse: (() -> Void)?
        var ended: Bool { finished || failure != nil }

        init(_ url: URL, range: String? = nil) {
            var request = URLRequest(url: url)
            range.map { request.setValue($0, forHTTPHeaderField: "Range") }
            self.request = request
        }
        func didReceive(_ response: URLResponse) { self.response = response as? HTTPURLResponse; onResponse?() }
        func didReceive(_ data: Data) { self.data += data }
        func didFinish() { finished = true }
        func didFailWithError(_ error: any Error) { failure = error }
    }

    private let web = WKWebView()
    private func wait(_ label: String, seconds: Double = 5, _ check: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if check() { return }; try? await Task.sleep(for: .milliseconds(5)) }
        XCTFail("超时：" + label)
    }
    private func send(_ handler: FileSchemeHandler, _ request: Request) async -> Request {
        handler.webView(web, start: request)
        await wait(request.request.url!.path) { request.ended }
        return request
    }

    func testRanges() async throws {
        let file = folder.appendingPathComponent("a.bin"), bytes = Data((0..<1_000).map { UInt8($0 % 251) })
        try bytes.write(to: file)
        let handler = FileSchemeHandler(), url = FileSchemeHandler.url(handler.register(.file(file)))
        for (range, status, expected, place) in [(nil, 200, 0..<1_000, nil), ("bytes=0-", 206, 0..<1_000, "bytes 0-999/1000"), ("bytes=0-1", 206, 0..<2, "bytes 0-1/1000"), ("bytes=100-100", 206, 100..<101, "bytes 100-100/1000"),
                                                 ("bytes=990-5000", 206, 990..<1_000, "bytes 990-999/1000"), ("bytes=0-18446744073709551615", 206, 0..<1_000, "bytes 0-999/1000"),
                                                 ("bytes=100-50", 416, 0..<0, "bytes */1000"), ("bytes=100-99", 416, 0..<0, "bytes */1000"),
                                                 // 看不懂的写法给整个文件
                                                 ("bytes=-5", 200, 0..<1_000, nil), ("bytes=2000-", 200, 0..<1_000, nil), ("bytes=x-y", 200, 0..<1_000, nil)] as [(String?, Int, Range<Int>, String?)] {
            let answer = await send(handler, Request(url, range: range)), label = range ?? "整个文件"
            XCTAssertEqual(answer.response?.statusCode, status, label)
            XCTAssertEqual(answer.data, bytes[expected], label)
            XCTAssertEqual(answer.response?.value(forHTTPHeaderField: "Content-Range"), place, label)
            XCTAssertEqual(answer.response?.value(forHTTPHeaderField: "Content-Length"), "\(expected.count)", label)
            XCTAssertTrue(answer.finished, label)
        }
    }

    /// 读到一半文件被截短：告诉网页失败，不能当成完整内容
    func testShortenedFileFails() async throws {
        let file = folder.appendingPathComponent("a.bin")
        try Data(count: 5 << 20).write(to: file)
        let handler = FileSchemeHandler(), url = FileSchemeHandler.url(handler.register(.file(file)))
        let whole = await send(handler, Request(url))
        XCTAssertEqual(whole.data.count, 5 << 20)
        XCTAssertTrue(whole.finished)
        let cut = Request(url)
        cut.onResponse = { truncate(file.path, 1_000) }
        _ = await send(handler, cut)
        XCTAssertFalse(cut.finished)
        XCTAssertNotNil(cut.failure)
    }

    func testCancelledRequestsLeaveNothingBehind() async throws {
        let file = folder.appendingPathComponent("a.bin")
        try Data(count: 8 << 20).write(to: file)
        let handler = FileSchemeHandler(), url = FileSchemeHandler.url(handler.register(.file(file)))
        var requests: [Request] = []
        for index in 0..<40 {
            let request = Request(url)
            requests.append(request)
            if index % 2 == 0 { request.onResponse = { [unowned request] in handler.webView(self.web, stop: request) } }
            handler.webView(web, start: request)
            if index % 5 == 0 { handler.webView(web, stop: request) }
        }
        await wait("其余的读完") { requests.enumerated().allSatisfy { $0.offset % 2 == 0 || $0.offset % 5 == 0 || $0.element.ended } }
        try await Task.sleep(for: .milliseconds(200))
        for (index, request) in requests.enumerated() where index % 2 == 0 || index % 5 == 0 {
            XCTAssertFalse(request.ended, "\(index)")
            XCTAssertEqual(request.data.count, 0, "\(index)")
        }
        XCTAssertEqual(pending(handler), 0)
    }
    /// 还没结束的请求数
    private func pending(_ handler: FileSchemeHandler) -> Int? { Mirror(reflecting: handler).children.compactMap { ($0.value as? Set<ObjectIdentifier>)?.count }.first }

    /// 真实网页：正常读完，以及读到一半换页
    func testRealPageLoadsAndCancels() async throws {
        let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try picture.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("a.png"))
        for index in 0..<20 {
            let big = folder.appendingPathComponent("\(index).bmp")
            FileManager.default.createFile(atPath: big.path, contents: Data("BM".utf8))
            truncate(big.path, 30 << 20)
        }
        try Data("<img src='a.png'><p>x</p>".utf8).write(to: folder.appendingPathComponent("good.html"))
        try Data((0..<20).map { "<img src='\($0).bmp'>" }.joined().utf8).write(to: folder.appendingPathComponent("slow.html"))
        let handler = FileSchemeHandler(), token = handler.register(.folder(folder), policy: FileSchemeHandler.documentPolicy), view = await OfflineWebView.make(handler: handler, scripts: false)
        for _ in 0..<3 {
            view.load(URLRequest(url: FileSchemeHandler.url(token, "slow.html")))
            await wait("开始读大图") { (self.pending(handler) ?? 0) > 3 }
            view.load(URLRequest(url: FileSchemeHandler.url(token, "good.html")))
            await wait("换页后全部结束") { !view.isLoading && self.pending(handler) == 0 }
            let width = try await view.callAsyncJavaScript("return document.images[0].naturalWidth", contentWorld: .defaultClient) as? Int
            XCTAssertEqual(width, 3)
        }
    }

    func testPolicies() {
        let page = FileSchemeHandler.documentPolicy
        XCTAssertFalse(page.contains(" file:"))
        for rule in ["script-src 'none'", "connect-src 'none'", "frame-src 'none'", "style-src anypeak-file: 'unsafe-inline'", "img-src anypeak-file: data: blob:", "font-src anypeak-file: data: blob:", "media-src anypeak-file: data: blob:"] { XCTAssertTrue(page.contains(rule + ";"), rule) }
        // Office 页面的规则由通用规则改写而来，改写落空会放开内联脚本
        XCTAssertFalse(OfficePage.policy.contains("'unsafe-eval'"))
    }

    /// 目录和管道不是文件：前者没有内容，后者一打开就一直等着
    func testOnlyRegularFilesAreServed() async throws {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("子目录"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("链接.txt"), withDestinationURL: folder.appendingPathComponent("a.txt"))
        mkfifo(folder.appendingPathComponent("管道").path, 0o600)
        let handler = FileSchemeHandler(), token = handler.register(.folder(folder)), direct = handler.register(.file(folder.appendingPathComponent("链接.txt")))
        for (url, status) in [(FileSchemeHandler.url(token, "a.txt"), 200), (FileSchemeHandler.url(token, "链接.txt"), 200), (FileSchemeHandler.url(direct), 200), (FileSchemeHandler.url(token, "子目录"), 404), (FileSchemeHandler.url(token), 404),
                              (FileSchemeHandler.url(token, "没有"), 404), (FileSchemeHandler.url(token, "管道"), 404)] {
            let answer = await send(handler, Request(url))
            XCTAssertEqual(answer.response?.statusCode, status, url.path)
        }
    }
}
