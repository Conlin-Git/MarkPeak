import Network
import WebKit
import XCTest
@testable import MarkPeak

@MainActor
final class WebDocTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("anypeak-web-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: "anypeak-web-tests")!
        defaults.removePersistentDomain(forName: "anypeak-web-tests")
        ReadingPositions.defaults = defaults
    }
    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        ReadingPositions.defaults.removePersistentDomain(forName: "anypeak-web-tests")
        ReadingPositions.defaults = .standard
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }
    private func wait(_ label: String, seconds: Double = 8, _ check: () async -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if await check() { return }; try? await Task.sleep(for: .milliseconds(30)) }
        XCTFail("超时：" + label)
    }
    private func opened(_ url: URL, text: String? = nil) async -> WebDocSession {
        let session = WebDocSession(url: url, text: text)
        await wait("加载 " + url.lastPathComponent) { session.canSuspend }
        return session
    }
    private func value(_ session: WebDocSession, _ code: String) async -> String { "\(await session.script(code) ?? "nil")" }

    // MARK: 隔离

    /// 各种会发请求的写法都连不到本机的监听端口，网页脚本一行也不执行
    func testNothingLeavesTheMachine() async throws {
        let listener = try NWListener(using: .tcp)
        let hits = Hits()
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            hits.add()
            connection.cancel()
        }
        listener.start(queue: .global())
        await wait("监听") { listener.port.map { $0.rawValue > 0 } == true }
        let site = "http://127.0.0.1:\(listener.port!.rawValue)"
        let html = """
        <!doctype html><html><head><title>原标题</title><script>document.title='执行了'</script>
        <link rel=preconnect href='\(site)'><link rel=prefetch href='\(site)/a'><link rel=preload as=image href='\(site)/b'><link rel=stylesheet href='\(site)/c'><link rel=icon href='\(site)/d'>
        <style>@import url('\(site)/e');@font-face{font-family:x;src:url('\(site)/f')}body{font-family:x;background:url('\(site)/g')}</style>
        <meta http-equiv=refresh content="0;url=\(site)/h"></head><body onload="document.title='执行了'">
        <img src='\(site)/i' onerror="document.title='执行了'"><img srcset='\(site)/j 1x'><iframe src='\(site)/k'></iframe><object data='\(site)/l'></object><embed src='\(site)/m'><video src='\(site)/n' autoplay></video>
        <svg><image href='\(site)/o'/></svg><script src='\(site)/p'></script><p>正文</p></body></html>
        """
        // 对照：普通网页视图会连过来，说明监听有效
        let open = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        open.loadHTMLString(html, baseURL: nil)
        await wait("对照组") { hits.count > 3 }
        open.stopLoading()
        try await Task.sleep(for: .milliseconds(300))
        hits.reset()

        let page = await opened(try write("a.html", html), text: html)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(hits.count, 0)
        let title = await value(page, "document.title"), text = await value(page, "document.querySelector('p').textContent")
        XCTAssertEqual(title, "原标题")
        XCTAssertEqual(text, "正文")
        listener.cancel()
    }

    func testLocalFilesStayInsideTheFolder() async throws {
        _ = try write("外面.css", "p{color:rgb(9,9,9)}")
        _ = try write("站点/样式/主题.css", "p{color:rgb(1,2,3)}")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("站点/偷看.css"), withDestinationURL: folder.appendingPathComponent("外面.css"))
        let html = "<link rel=stylesheet href='样式/主题.css'><link rel=stylesheet href='偷看.css'><link rel=stylesheet href='../外面.css'><link rel=stylesheet href='\(folder.appendingPathComponent("外面.css").absoluteString)'><p>x</p>"
        let page = await opened(try write("站点/首页.html", html), text: html)
        let color = await value(page, "getComputedStyle(document.querySelector('p')).color")
        XCTAssertEqual(color, "rgb(1, 2, 3)")
    }

    /// 样式、图片、字体和视频都从所在目录读；写成 file: 的地址一律不加载，哪怕就在同一个目录
    func testPageResourcesAndFileAddresses() async throws {
        let picture = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try picture.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("图 1.png"))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/System/Library/Fonts/Monaco.ttf"), to: folder.appendingPathComponent("字.ttf"))
        _ = try write("主题.css", "@import '次级.css'; @font-face{font-family:甲;src:url('字.ttf')} p{font-family:甲;color:rgb(1,2,3)}")
        _ = try write("次级.css", "p{background-color:rgb(4,5,6)}")
        _ = try write("矢量.svg", "<svg xmlns='http://www.w3.org/2000/svg' width='7' height='5'><rect width='7' height='5' fill='red'/></svg>")
        let address = folder.absoluteString, png = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='9' height='9'/%3E"
        let html = """
        <link rel=stylesheet href='主题.css'><link rel=stylesheet href='\(address)绝对.css'><style>@font-face{font-family:乙;src:url('\(folder.appendingPathComponent("字.ttf").absoluteString)')}</style>
        <p>x</p><img src='图 1.png'><img src='矢量.svg'><img src="\(png)"><img src='\(folder.appendingPathComponent("图 1.png").absoluteString)'>
        """
        _ = try write("绝对.css", "p{color:rgb(9,9,9)}")
        let page = await opened(try write("首页.html", html), text: html)
        let sizes = await value(page, "[...document.images].map((i) => i.naturalWidth).join()"), style = await value(page, "getComputedStyle(document.querySelector('p')).color + getComputedStyle(document.querySelector('p')).backgroundColor")
        XCTAssertEqual(sizes, "3,7,9,0")
        XCTAssertEqual(style, "rgb(1, 2, 3)rgb(4, 5, 6)")
        for (name, state) in [("甲", "loaded"), ("乙", "error")] {
            await page.script("[...document.fonts].find((f) => f.family.includes('\(name)')).load().catch(() => 0), 0")
            await wait("字体 " + name) { await self.value(page, "[...document.fonts].find((f) => f.family.includes('\(name)')).status") == state }
        }
    }

    func testEditingShowsOnReturn() async throws {
        let page = await opened(try write("a.html", "<p>旧</p>"), text: "<p>旧</p>")
        page.mode = .source
        page.update("<p>新的</p>")
        page.mode = .page
        await wait("刷新") { page.canSuspend }
        let text = await value(page, "document.querySelector('p').textContent")
        XCTAssertEqual(text, "新的")
    }

    func testPageCannotReloadItself() async throws {
        let html = "<meta http-equiv=refresh content=0><p>x</p>", page = await opened(try write("a.html", html), text: html)
        await page.script("document.querySelector('p').id = 'same'")
        try await Task.sleep(for: .milliseconds(1500))
        let mark = await value(page, "document.querySelector('p').id")
        XCTAssertEqual(mark, "same")
    }

    // MARK: 查找与释放

    func testFindAcrossInlineTags() async throws {
        let html = "<p>你好<b>世</b>界，你好世界</p><p>你好</p><p>世界</p><div style='display:none'>你好世界</div>" + String(repeating: "<p>x</p>", count: 200) + "<p>末尾 Hello</p>"
        let page = await opened(try write("a.html", html), text: html)
        page.showFind()
        page.find.query = "你好世界"
        await wait("查找") { page.find.count == 2 }
        XCTAssertEqual(page.find.status, "1/2")
        page.findPrevious()
        XCTAssertEqual(page.find.index, 2)
        page.find.query = "hello"
        await wait("滚到末尾") { await (page.script("scrollY") as? Double ?? 0) > 1000 }
    }

    func testSuspendKeepsPlace() async throws {
        let html = String(repeating: "<p>x</p>", count: 400)
        let page = await opened(try write("a.html", html), text: html)
        await page.script("scrollTo(0, 2000)")
        await wait("记下位置") { await (page.script("scrollY") as? Double ?? 0) > 1900 }
        try await Task.sleep(for: .milliseconds(1300)) // 不可见时网页的定时器最慢一秒一次
        page.suspend()
        XCTAssertTrue(page.isSuspended)
        XCTAssertNil(page.webView)
        page.resume()
        await wait("恢复") { page.canSuspend }
        let place = await page.script("scrollY") as? Double ?? 0
        XCTAssertEqual(place, 2000, accuracy: 20)
    }

    // MARK: 存档

    func testMHTML() async throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let mhtml = ["From: <Saved by Blink>", "Subject: =?utf-8?Q?x?=", "MIME-Version: 1.0", "Content-Type: multipart/related;", "\ttype=\"text/html\";", "\tboundary=\"----B--x\"", "", "",
                     "------B--x", "Content-Type: text/html; charset=gb2312", "Content-ID: <page@x>", "Content-Transfer-Encoding: quoted-printable", "Content-Location: https://example.com/a/index.html?id=1", "",
                     "<html><head><meta http-equiv=3D\"Content-Security-Policy\" content=3D\"default-src 'self'\">", "<link rel=3Dstylesheet href=3D\"https://cdn.example.com/s.css?v=3D1&amp;x=3D2\"></head>",
                     "<body><p>=C4=E3=BA=C3=", "</p><img id=3Da src=3D\"cid:pic@x\"><img id=3Db src=3D\"/img/b.png\"><img id=3Dc src=3D\"https://other.example.com/none.png\"><a href=3D\"https://example.com/other\">=C1=B4</a></body></html>",
                     "------B--x", "Content-Type: text/css", "Content-Location: https://cdn.example.com/s.css?v=1&x=2", "", "p{color:rgb(4,5,6)}",
                     "------B--x", "Content-Type: image/png", "Content-ID: <pic@x>", "Content-Transfer-Encoding: base64", "", png,
                     "------B--x", "Content-Type: image/png", "Content-Location: https://example.com/img/b.png", "Content-Transfer-Encoding: base64", "", png, "------B--x--", ""].joined(separator: "\r\n")
        let page = await opened(try write("存档.mhtml", mhtml))
        let text = await value(page, "document.querySelector('p').textContent"), color = await value(page, "getComputedStyle(document.querySelector('p')).color")
        XCTAssertEqual(text, "你好")
        XCTAssertEqual(color, "rgb(4, 5, 6)")
        let sizes = await value(page, "['a','b','c'].map((id) => document.getElementById(id).naturalWidth).join()"), link = await value(page, "document.querySelector('a').href")
        XCTAssertEqual(sizes, "2,2,0")
        XCTAssertEqual(link, "https://example.com/other")
        XCTAssertEqual(page.page?.address("about"), "https://example.com/about")
    }

    func testWebArchive() async throws {
        func resource(_ url: String, _ type: String, _ data: Data) -> [String: Any] { ["WebResourceURL": url, "WebResourceMIMEType": type, "WebResourceData": data, "WebResourceTextEncodingName": "UTF-8"] }
        let archive: [String: Any] = ["WebMainResource": resource("https://example.com/n/1.html", "text/html", Data("<link rel=stylesheet href='../s/a.css'><p>存档</p><script>document.title='x'</script>".utf8)),
                                      "WebSubresources": [resource("https://example.com/s/a.css", "text/css", Data("p{color:rgb(7,8,9)}".utf8))]]
        let url = folder.appendingPathComponent("a.webarchive")
        try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0).write(to: url)
        let page = await opened(url), color = await value(page, "getComputedStyle(document.querySelector('p')).color")
        XCTAssertEqual(color, "rgb(7, 8, 9)")
        XCTAssertNil(SavedPage(webArchive: Data("x".utf8)))
    }

    // MARK: 电子书

    private func epub(_ name: String, nav: Bool = true, extra: [String: String] = [:], raw: [String: Data] = [:]) throws -> URL {
        var files = ["mimetype": "application/epub+zip", "META-INF/container.xml": "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='OEBPS/book.opf'/></rootfiles></container>",
                     "OEBPS/text/c1.xhtml": "<html xmlns='http://www.w3.org/1999/xhtml'><head><title/></head><body><h1>序</h1><p>开头</p><p><a href='c2.xhtml#mid'>去第二章</a></p></body></html>",
                     // 不规范：未定义的实体和没闭合的标签
                     "OEBPS/text/c2.xhtml": "<html xmlns='http://www.w3.org/1999/xhtml'><head><title/></head><body><h1>第一章&nbsp;雪</h1>" + String(repeating: "<p>段落<br></p>", count: 200) + "<h2 id='mid'>中段</h2>" + String(repeating: "<p>雪夜</p>", count: 80) + "</body></html>",
                     "OEBPS/text/c3.xhtml": "<html xmlns='http://www.w3.org/1999/xhtml'><body><p>结尾，雪停了</p></body></html>",
                     "OEBPS/nav.xhtml": "<html xmlns='http://www.w3.org/1999/xhtml' xmlns:epub='http://www.idpf.org/2007/ops'><body><nav epub:type='landmarks'><ol><li><a href='x'>别的</a></li></ol></nav><nav epub:type='toc'><ol><li><a href='text/c1.xhtml'>序</a></li><li><span>正文</span><ol><li><a href='text/c2.xhtml'>第一章 雪</a><ol><li><a href='text/c2.xhtml#mid'>中段</a></li></ol></li></ol></li></ol></nav></body></html>",
                     "OEBPS/toc.ncx": "<ncx xmlns='http://www.daisy.org/z3986/2005/ncx/'><navMap><navPoint><navLabel><text>旧目录一</text></navLabel><content src='text/c1.xhtml'/><navPoint><navLabel><text>旧目录二</text></navLabel><content src='text/c2.xhtml#mid'/></navPoint></navPoint></navMap></ncx>"]
        files["OEBPS/book.opf"] = "<package xmlns='http://www.idpf.org/2007/opf'><metadata xmlns:dc='http://purl.org/dc/elements/1.1/'><dc:title>雪书</dc:title><dc:creator>甲</dc:creator></metadata><manifest><item id='c' href='text/c3.xhtml' media-type='application/xhtml+xml'/><item id='a' href='text/c1.xhtml' media-type='application/xhtml+xml'/><item id='b' href='text/c2.xhtml' media-type='application/xhtml+xml'/>\(nav ? "<item id='n' href='nav.xhtml' properties='nav' media-type='application/xhtml+xml'/>" : "")<item id='x' href='toc.ncx' media-type='application/x-dtbncx+xml'/></manifest><spine toc='x'><itemref idref='a'/><itemref idref='b'/><itemref idref='c'/></spine></package>"
        files.merge(extra) { $1 }
        let url = folder.appendingPathComponent(name)
        try ArchiveTests.zip(files.sorted { $0.key < $1.key }.map { (Data($0.key.utf8), raw[$0.key] ?? Data($0.value.utf8), 0o100644) }).write(to: url)
        return url
    }

    func testBookStructure() throws {
        let book = try EpubBook(try epub("a.epub"))
        XCTAssertEqual([book.title, book.author], ["雪书", "甲"])
        XCTAssertEqual(book.chapters, ["OEBPS/text/c1.xhtml", "OEBPS/text/c2.xhtml", "OEBPS/text/c3.xhtml"])
        XCTAssertEqual(book.contents.map { [$0.title, "\($0.depth)", $0.chapter.map(String.init) ?? "-", $0.fragment] }, [["序", "0", "0", ""], ["正文", "0", "-", ""], ["第一章 雪", "1", "1", ""], ["中段", "2", "1", "mid"]])
        XCTAssertEqual(book.title(of: 2), "第一章 雪")
        XCTAssertEqual(try EpubBook(try epub("b.epub", nav: false)).contents.map(\.title), ["旧目录一", "旧目录二"])
        XCTAssertEqual(EpubBook.resolve("../../../../etc/passwd", base: "OEBPS/text").path, "etc/passwd")
    }

    func testProtectedBookIsRefused() throws {
        let rights = "<encryption xmlns:enc='http://www.w3.org/2001/04/xmlenc#'><enc:CipherReference URI='OEBPS/text/c2.xhtml'/></encryption>"
        XCTAssertThrowsError(try EpubBook(try epub("a.epub", extra: ["META-INF/encryption.xml": rights]))) { XCTAssertEqual($0 as? EpubBook.Problem, .protected) }
        XCTAssertThrowsError(try EpubBook(try write("b.epub", "x"))) { XCTAssertEqual($0 as? EpubBook.Problem, .damaged) }
    }

    func testReadingRemembersPlace() async throws {
        let url = try epub("a.epub"), page = await opened(url)
        page.turn(1)
        await wait("第二章") { page.canSuspend }
        // 严格解析失败后按普通网页显示，内容完整
        let count = await page.script("document.querySelectorAll('p').length") as? Int
        XCTAssertGreaterThanOrEqual(count ?? 0, 280)
        page.open(chapter: 1, fragment: "mid")
        await wait("定位") { await (page.script("scrollY") as? Double ?? 0) > 1000 }
        let place = await page.script("scrollY") as? Double ?? 0
        XCTAssertGreaterThan(place, 1000)
        page.savePosition()
        let again = await opened(url)
        XCTAssertEqual(again.chapter, 1)
        let restored = await again.script("scrollY") as? Double ?? 0
        XCTAssertEqual(restored, place, accuracy: 30)
    }

    /// 上一页刚载入完就又翻页：晚到的通知不能算到新页头上，也不能让新页打不开
    func testTurningPagesQuickly() async throws {
        let url = try epub("quick.epub")
        for delay in [0, 0.2, 0.5, 1, 2, 3, 4, 6, 9] {
            ReadingPositions.save(0, for: url)
            let page = await opened(url), web = try XCTUnwrap(page.webView)
            var turned = false
            let watch = web.observe(\.isLoading) { _, _ in MainActor.assumeIsolated {
                guard !turned, !web.isLoading, page.chapter == 1 else { return }
                turned = true
                if delay == 0 { page.turn(1) } else { DispatchQueue.main.asyncAfter(deadline: .now() + delay / 1000) { page.turn(1) } }
            } }
            page.turn(1)
            await wait("第三章 \(delay)") { page.chapter == 2 && page.canSuspend }
            watch.invalidate()
            let shown = await value(page, "document.URL.split('/').pop() + ' ' + document.contentType")
            XCTAssertEqual(shown, "c3.xhtml application/xhtml+xml", "\(delay)")
            page.turn(-1)
            await wait("翻回第二章 \(delay)") { page.chapter == 1 && page.canSuspend }
            let count = await page.script("document.querySelectorAll('p').length") as? Int
            XCTAssertGreaterThanOrEqual(count ?? 0, 280, "\(delay)")
        }
    }

    /// 全书查找认得 UTF-16 和国标编码的章节
    func testFindInOtherEncodings() throws {
        let page = { (name: String) in "<?xml version='1.0' encoding='\(name)'?><html xmlns='http://www.w3.org/1999/xhtml'><head><title/></head><body><p>雪停了，关键词在这里</p><p>末</p></body></html>" }
        var damaged = Data(page("utf-8").utf8)
        damaged.replaceSubrange(damaged.range(of: Data("末".utf8))!, with: [0xe6, 0x9c]) // 少一个字节
        let gb = EditableTextDocument.chinese, plain = "<p>雪雪雪雪</p>"
        for (name, data) in [("UTF-8", Data(page("utf-8").utf8)), ("UTF-16 带标记", page("utf-16").data(using: .utf16)!), ("UTF-16LE", page("utf-16").data(using: .utf16LittleEndian)!), ("UTF-16BE", page("utf-16").data(using: .utf16BigEndian)!),
                             ("GB18030", page("gb18030").data(using: gb)!), ("GB18030 另一种长度", (page("gb18030") + " ").data(using: gb)!), ("个别字节损坏", damaged)] {
            let book = try EpubBook(try epub("e.epub", raw: ["OEBPS/text/c3.xhtml": data]))
            XCTAssertTrue(book.text(2).contains("雪停了，关键词在这里"), name)
            let loose = String(decoding: try XCTUnwrap(book.content("OEBPS/text/c3.xhtml", strict: false)).data, as: UTF8.self)
            XCTAssertTrue(loose.contains("关键词在这里"), name)
        }
        // 国标的字节当成 UTF-16 也能读，不能因此认错
        let tricky = "<p>\(String(repeating: "啊", count: 20))</p>".data(using: gb)!
        XCTAssertTrue(XHTML.text(tricky).contains("啊啊"))
        XCTAssertTrue(String(decoding: XHTML.loosen(tricky), as: UTF8.self).contains("啊啊"))
        XCTAssertTrue(XHTML.text(Data(plain.utf8)).contains("雪雪"))
    }

    /// 存档里伪造的网址不能借点击链接打开别的应用
    func testSavedPageOpensOnlyWebAddresses() throws {
        for (address, expected) in [("https://example.com/a/b.html", "https://example.com/other/x"), ("http://example.com/", "http://example.com/other/x"), ("HTTPS://Example.com/a", "https://example.com/other/x"), ("httpx://evil/a", nil), ("http-run://evil/a", nil), ("https.app://evil/a", nil), ("ftp://a/b", nil), ("file:///tmp/a.html", nil)] {
            let archive = ["WebMainResource": ["WebResourceURL": address, "WebResourceMIMEType": "text/html", "WebResourceData": Data("<p>x</p>".utf8)]]
            let page = try XCTUnwrap(SavedPage(webArchive: try PropertyListSerialization.data(fromPropertyList: archive, format: .binary, options: 0)))
            XCTAssertEqual(page.address("other/x"), expected, address)
        }
        let page = try XCTUnwrap(SavedPage(mhtml: Data("Content-Type: text/html\r\nContent-Location: https://example.com/a\r\n\r\n<p>x</p>".utf8)))
        XCTAssertEqual(page.address("http/other.com/y"), "http://other.com/y")
    }

    func testFindThroughTheBook() async throws {
        let page = await opened(try epub("a.epub"))
        page.showFind()
        page.find.query = "雪停了"
        await wait("翻到第三章") { page.chapter == 2 && page.find.count == 1 }
        page.find.query = "雪"
        await wait("各章") { page.find.chapters == [1, 2] && page.find.count == 1 }
        page.findPrevious()
        await wait("上一章最后一处") { page.chapter == 1 && page.find.count == 81 && page.find.index == 81 }
        page.findNext()
        await wait("回到第三章") { page.chapter == 2 && page.find.index == 1 }
    }

    func testBoundarySearchBeforeFirstNavigation() async throws {
        let page = WebDocSession(url: try epub("early.epub"), text: nil)
        XCTAssertNil(page.webView)
        page.showFind()
        page.find.query = "雪停了"
        await wait("首屏加载前查找也要定位到第三章") {
            page.find.chapters == [2] && page.chapter == 2 && page.find.count == 1
        }
    }

    func testBoundaryClosedSearchCannotTurnBookPages() async throws {
        let page = await opened(try epub("cancel.epub"))
        page.showFind()
        page.find.query = "雪停了"
        page.hideFind()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(page.chapter, 0)
        XCTAssertTrue(page.find.chapters.isEmpty)
        XCTAssertEqual(page.find.count, 0)
        page.showFind()
        await wait("重开查找后可以翻页") { page.chapter == 2 && page.find.count == 1 }
    }

    func testBoundaryManualChapterWithMatchesStartsWithoutCurrentHit() async throws {
        for forward in [true, false] {
            let page = await opened(try epub(forward ? "forward.epub" : "backward.epub"))
            page.showFind()
            page.find.query = "雪"
            page.open(chapter: 1)
            await wait("手动进入有多处匹配的章节") { page.find.chapters == [1, 2] && page.find.count == 81 }
            XCTAssertEqual(page.chapter, 1)
            XCTAssertEqual(page.find.index, 0)
            XCTAssertTrue(page.find.status.contains("共 81 处"))
            if forward { page.findNext() } else { page.findPrevious() }
            let expected = forward ? 1 : 81
            XCTAssertEqual(page.find.index, expected)
            await wait("定位到本章指定的匹配") {
                await page.script("CSS.highlights?.get('ap-now')?.has(AP.hits[\(expected - 1)]) ?? (getSelection().rangeCount > 0)") as? Bool == true
            }
            XCTAssertEqual(page.chapter, 1)
        }
    }

    func testBoundaryManualNavigationAfterWholeBookSearch() async throws {
        let page = await opened(try epub("late-turn.epub"))
        page.open(chapter: 2)
        await wait("初始位置") { page.chapter == 2 && page.canSuspend }
        page.showFind()
        page.find.query = "雪"
        await wait("全书扫描完成") { page.find.chapters == [1,2] && page.find.index == 1 }
        page.open(chapter: 1, fragment: "mid")
        await wait("手动进入有锚点的章节") { page.find.count == 81 }
        XCTAssertEqual(page.find.index, 0)
        page.findNext()
        XCTAssertEqual(page.find.index, 1)
        page.findPrevious()
        await wait("明确向前切章") { page.chapter == 2 && page.find.index == 1 }
    }

    func testBoundarySameChapterAnchorResetsCurrentMatch() async throws {
        let page = await opened(try epub("same-anchor.epub"))
        page.open(chapter: 2)
        await wait("进入第三章") { page.chapter == 2 && page.canSuspend }
        page.showFind()
        page.find.query = "雪"
        await wait("完成全书查找") { page.find.chapters == [1, 2] && page.find.index == 1 }
        page.findPrevious()
        await wait("第二章末处") { page.chapter == 1 && page.find.index == 81 }
        page.open(chapter: 1, fragment: "mid")
        XCTAssertEqual(page.find.index, 0)
        XCTAssertEqual(page.find.count, 81)
        XCTAssertEqual(page.find.chapters, [1, 2])
        await wait("移除上一处的单独高亮") {
            await page.script("CSS.highlights ? !CSS.highlights.has('ap-now') : !getSelection().rangeCount") as? Bool == true
        }
        page.findNext()
        XCTAssertEqual(page.chapter, 1)
        XCTAssertEqual(page.find.index, 1)
    }

    func testBoundaryManualChapterSelectionWinsOverPendingSearch() async throws {
        let page = await opened(try epub("manual.epub"))
        page.showFind()
        page.find.query = "雪停了"
        page.open(chapter: 1)
        await wait("保留全书命中") { page.find.chapters == [2] }
        XCTAssertEqual(page.chapter, 1)
        page.findNext()
        await wait("明确查找下一处时再翻章") { page.chapter == 2 && page.find.count == 1 }
    }
}

private final class Hits: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
    func reset() { lock.withLock { value = 0 } }
}
