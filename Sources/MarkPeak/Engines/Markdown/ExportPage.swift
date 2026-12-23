import AppKit
import MarkPeakStyle
import PDFKit
import WebKit

/// 离屏导出页：用独立的网页把文稿排成预览的样子，不影响正在编辑的窗口。
@MainActor
final class ExportPage: NSObject, WKNavigationDelegate {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let webView: WKWebView
    /// 打印需要一个窗口承载，它从不显示
    private let host: NSWindow
    private let templateURL: URL
    private var loading: CheckedContinuation<Void, Error>?
    private var printing: CheckedContinuation<Bool, Never>?

    init(templateURL: URL, width: CGFloat, height: CGFloat = 1200, style: ReadingStyle, dark: Bool = false) {
        self.templateURL = templateURL
        let config = WKWebViewConfiguration()
        config.userContentController.addUserScript(WKUserScript(source: style.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: config)
        host = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        super.init()
        host.isReleasedWhenClosed = false
        webView.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        webView.navigationDelegate = self
    }

    func open(_ markdown: String, base: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            loading = continuation
            webView.loadFileURL(templateURL, allowingReadAccessTo: URL(fileURLWithPath: "/"))
        }
        _ = try await call("MarkPeak.render(src, base, false, 1); await MarkPeak.ready(); return true", ["src": markdown, "base": base])
    }

    @discardableResult
    func call(_ script: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
    }

    // MARK: 截图

    /// 截取视口中的一块，按 scale 放大后得到精确的像素尺寸
    func snapshot(_ rect: CGRect, scale: CGFloat) async throws -> CGImage {
        let config = WKSnapshotConfiguration()
        config.rect = rect
        config.snapshotWidth = NSNumber(value: Double(rect.width * scale))
        config.afterScreenUpdates = false
        let image = try await webView.takeSnapshot(configuration: config)
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw Failure(message: "没有生成图片。") }
        let width = Int((rect.width * scale).rounded()), height = Int((rect.height * scale).rounded())
        if source.width == width, source.height == height { return source }
        let context = try Self.bitmap(width: width, height: height)
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw Failure(message: "没有生成图片。") }
        return result
    }

    nonisolated static func bitmap(width: Int, height: Int) throws -> CGContext {
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(message: "图片太大，内存不足。") }
        context.interpolationQuality = .high
        return context
    }

    nonisolated static func png(_ image: CGImage) throws -> Data {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw Failure(message: "没有生成图片。") }
        return data
    }

    // MARK: 长图

    /// 每张图的上下边界。太高的文稿在两块内容之间分张
    nonisolated static func slices(height: CGFloat, breaks: [CGFloat], limit: CGFloat) -> [ClosedRange<CGFloat>] {
        var result: [ClosedRange<CGFloat>] = []
        var top: CGFloat = 0
        while height - top > limit {
            // 单块内容比一张图还高时只能从中间切开
            let cut = breaks.last { $0 > top + limit * 0.3 && $0 <= top + limit } ?? top + limit
            result.append(top...cut)
            top = cut
        }
        if height > top { result.append(top...height) }
        return result
    }

    /// 逐张交给 write，避免所有图片同时留在内存里
    func images(scale: CGFloat, limit: CGFloat, write: (_ image: CGImage, _ index: Int, _ count: Int) async throws -> Void) async throws {
        guard let info = try await call("return MarkPeak.pageBreaks()") as? [String: Any],
              let height = (info["height"] as? NSNumber)?.doubleValue, height > 0 else { throw Failure(message: "没有可以导出的内容。") }
        let breaks = (info["tops"] as? [NSNumber] ?? []).map { CGFloat($0.doubleValue) }
        let pages = Self.slices(height: height, breaks: breaks, limit: limit)
        let width = webView.bounds.width, viewport = webView.bounds.height
        for (index, page) in pages.enumerated() {
            let pixels = Int(((page.upperBound - page.lowerBound) * scale).rounded())
            let context = try Self.bitmap(width: Int((width * scale).rounded()), height: pixels)
            var y = page.lowerBound
            while y < page.upperBound {
                let step = min(viewport, page.upperBound - y)
                let scrolled = (try await call("window.scrollTo(0, y); return window.scrollY", ["y": Double(y)]) as? NSNumber)?.doubleValue ?? 0
                let image = try await snapshot(CGRect(x: 0, y: y - scrolled, width: width, height: step), scale: scale)
                context.draw(image, in: CGRect(x: 0, y: CGFloat(pixels) - (y - page.lowerBound + step) * scale, width: width * scale, height: step * scale))
                y += step
            }
            guard let image = context.makeImage() else { throw Failure(message: "没有生成图片。") }
            try await write(image, index, pages.count)
        }
    }

    // MARK: PDF

    nonisolated static let targetOrigin = "https://markpeak.invalid/target/"

    func pdf(_ options: PDFOptions, title: String) async throws -> Data {
        let found = try await call("return MarkPeak.markTargets(origin)", ["origin": Self.targetOrigin]) as? [[String: Any]] ?? []
        let targets = found.map { PDFFinisher.Target(id: $0["id"] as? String ?? "", level: ($0["level"] as? NSNumber)?.intValue ?? 0, title: $0["title"] as? String ?? "") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("MarkPeak-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let info = options.printInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
        let operation = webView.printOperation(with: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        operation.jobTitle = title
        operation.view?.frame = NSRect(origin: .zero, size: info.paperSize)
        let printed = await withCheckedContinuation { continuation in
            printing = continuation
            operation.runModal(for: host, delegate: self, didRun: #selector(printed(_:success:contextInfo:)), contextInfo: nil)
        }
        guard printed else { throw Failure(message: "系统没有生成 PDF。") }
        // 页数多时处理要好几秒，不占用主线程
        return try await Task.detached(priority: .userInitiated) { [templateURL] in
            try PDFFinisher.finish(file, targets: targets, options: options, title: title, template: templateURL)
        }.value
    }

    // MARK: 简历

    struct Sheets {
        let count: Int
        let size: CGSize
        let step: CGFloat
    }

    /// 切换到原始大小的 A4 纸面。不是简历时返回 nil
    func sheets() async throws -> Sheets? {
        guard let info = try await call("return MarkPeak.sheets()") as? [String: Any] else { return nil }
        func number(_ key: String) -> CGFloat { CGFloat((info[key] as? NSNumber)?.doubleValue ?? 0) }
        guard number("count") >= 1, number("width") > 0, number("height") > 0 else { throw Failure(message: "没有可以导出的内容。") }
        return Sheets(count: Int(number("count")), size: CGSize(width: number("width"), height: number("height")), step: number("step"))
    }

    /// 屏幕上的每张纸直接成为 PDF 的一页，换行、分页和预览完全一致
    func resumePDF(title: String) async throws -> Data {
        guard let sheets = try await sheets() else { throw Failure(message: "这篇文稿不是简历。") }
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: PDFOptions.Paper.a4.size)
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &box, [kCGPDFContextTitle: title, kCGPDFContextCreator: AppBrand.displayName] as CFDictionary)
        else { throw Failure(message: "无法生成 PDF。") }
        let scale = box.width / sheets.size.width
        for index in 0..<sheets.count {
            let config = WKPDFConfiguration()
            config.rect = CGRect(x: 0, y: CGFloat(index) * sheets.step, width: sheets.size.width, height: sheets.size.height)
            guard let page = PDFDocument(data: try await webView.pdf(configuration: config))?.page(at: 0), let source = page.pageRef else {
                throw Failure(message: "系统没有生成 PDF。")
            }
            context.beginPDFPage(nil)
            context.saveGState()
            context.scaleBy(x: scale, y: scale)
            context.drawPDFPage(source)
            context.restoreGState()
            for note in page.annotations {
                guard let url = (note.action as? PDFActionURL)?.url ?? note.url, !url.isFileURL else { continue }
                context.setURL(url as CFURL, for: note.bounds.applying(CGAffineTransform(scaleX: scale, y: scale)))
            }
            context.endPDFPage()
        }
        context.closePDF()
        return PDFTextRepair.repair(data as Data)
    }

    /// 每张纸一张图片
    func resumeImages(scale: CGFloat, write: (_ image: CGImage, _ index: Int, _ count: Int) async throws -> Void) async throws {
        guard let sheets = try await sheets() else { throw Failure(message: "这篇文稿不是简历。") }
        webView.setFrameSize(sheets.size)
        for index in 0..<sheets.count {
            let y = CGFloat(index) * sheets.step
            let scrolled = (try await call("window.scrollTo(0, y); return window.scrollY", ["y": Double(y)]) as? NSNumber)?.doubleValue ?? 0
            try await write(try await snapshot(CGRect(origin: CGPoint(x: 0, y: y - scrolled), size: sheets.size), scale: scale), index, sheets.count)
        }
    }

    @objc private func printed(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        printing?.resume(returning: success)
        printing = nil
    }

    // MARK: Word

    func word(title: String, resume: ResumeState? = nil) async throws -> Data {
        var photo: (data: Data, ext: String)?
        if let resume {
            _ = try await sheets()
            if let src = try await call("return document.querySelector('.mp-photo img')?.src || ''") as? String, let url = URL(string: src), url.isFileURL {
                photo = PictureCrop.render(url, photo: resume.crop)
            }
        }
        guard let json = try await call("return JSON.stringify(MarkPeak.wordModel())") as? String else { throw Failure(message: "没有可以导出的内容。") }
        let blocks = try JSONDecoder().decode([WordBlock].self, from: Data(json.utf8))
        var writer = DocxWriter(title: title, resume: resume, photo: photo)
        for run in blocks.flatMap(\.allRuns) {
            guard let shot = run.shot else { continue }
            // 本地位图直接放原图，其余（公式、图表、网络图片、SVG）截图
            if let src = run.src, let url = URL(string: src), url.isFileURL, let original = DocxWriter.original(url) {
                writer.add(original.data, ext: original.ext, for: shot, key: url.path)
                continue
            }
            let rect = try await call("return MarkPeak.shotRect(i)", ["i": shot]) as? [String: Any] ?? [:]
            func value(_ key: String) -> CGFloat { CGFloat((rect[key] as? NSNumber)?.doubleValue ?? 0) }
            let frame = CGRect(x: value("left"), y: value("top"), width: value("width"), height: value("height"))
            guard frame.width >= 1, frame.height >= 1 else { continue }
            if frame.maxY > webView.bounds.height { webView.setFrameSize(NSSize(width: webView.bounds.width, height: min(8000, frame.height + 60))) }
            writer.add(try Self.png(await snapshot(frame, scale: 3)), ext: "png", for: shot, key: nil)
        }
        return try writer.finish(blocks)
    }

    // MARK: WebKit 代理

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading?.resume()
        loading = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(Failure(message: "导出页意外退出，请重试。")) }

    private func fail(_ error: Error) {
        loading?.resume(throwing: error)
        loading = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.standardizedFileURL == templateURL.standardizedFileURL && action.navigationType != .linkActivated ? .allow : .cancel)
    }
}
