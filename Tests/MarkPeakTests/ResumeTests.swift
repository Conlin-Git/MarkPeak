import AppKit
import PDFKit
import XCTest
@testable import MarkPeak

/// 简历排版：日期写回、智能一页、分页
@MainActor
final class ResumeLayoutTests: WebScriptTestCase {
    static let resume = """
        ---
        resume: classic
        ---

        # 林小舟

        前端工程师 · 上海 · 13800001234 · lin@mail.com

        ## 工作经历

        ### 云帆科技 · **高级**工程师 | 2022.03 - 至今

        - 负责图片编辑器，首屏从 4.2 秒降到 1.6 秒
        - 第二条

        ### 星河网络 · 工程师｜2019.07 - 2022.02

        - 第三条

        ## 教育经历

        ### 某大学 · 本科 | 2015.09 - 2019.06
        """

    func testEntryDatesKeepSource() async throws {
        try await check(#"""
          MarkPeak.render(source, '', false, ++revision);
          expect('日期', JSON.stringify([...root.querySelectorAll('.mp-date')].map(n => n.textContent)), '["2022.03 - 至今","2019.07 - 2022.02","2015.09 - 2019.06"]');
          expect('标题', root.querySelector('.mp-entry-title').textContent.trim(), '云帆科技 · 高级工程师');
          expect('不显示文首信息', String(!!root.querySelector('.mp-front')), 'false');
          MarkPeak.setMode(true);
          expect('切换不改源码', MarkPeak.editSnapshot(revision).markdown, source);
          for (const needle of ['云帆科技', '高级', '第三条', '林小舟']) keeps(needle, source, needle);
          keeps('改日期', source, '2022.03');
          keeps('全角竖线', source, '2019.07');
          expect('清空日期', edit(source, () => { root.querySelector('.mp-date').textContent = ''; }).split('\n')[10].trim(), '### 云帆科技 · **高级**工程师');
          const enter = () => root.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
          for (const inDate of [true, false]) {
            expect('标题后回车', edit(source, () => {
              const date = root.querySelector('.mp-date');
              const at = inDate ? date.firstChild : date.previousSibling;
              getSelection().collapse(at, at.data.length);
              if (enter()) throw new Error('没有接管回车');
              type('新的一行');
            }), source.replace('2022.03 - 至今\n', '2022.03 - 至今\n\n新的一行\n'));
          }
          // 普通文稿里的竖线不受影响
          MarkPeak.render('### 甲 | 乙', '', false, ++revision);
          expect('普通文稿', root.querySelector('h3').textContent + !!root.querySelector('.mp-date') + document.body.classList.contains('mp-resume'), '甲 | 乙falsefalse');
          expect('样式已清除', root.style.cssText, '');
          """#, arguments: ["source": Self.resume])
    }

    func testQuotedSettingsKeepHashSigns() async throws {
        try await check(#"""
          const photo = (line) => {
            MarkPeak.render('---\nresume: classic\n' + line + '\n---\n\n# 甲\n', 'file:///tmp/doc/', false, ++revision);
            return decodeURIComponent(root.querySelector('.mp-photo img')?.src ?? '无').replace('file:///tmp/doc/', '');
          };
          expect('带 #', photo('photo: "证件照 #2.jpg"'), '证件照 #2.jpg');
          expect('带 # 和注释', photo("photo: '证件照 #2.jpg'   # 说明"), '证件照 #2.jpg');
          expect('没有引号', photo('photo: a.jpg # 说明'), 'a.jpg');
          expect('普通引号', photo('photo: "a b.jpg"'), 'a b.jpg');
          expect('颜色', (photo('color: "#1E6B4F" # 墨绿'), root.style.getPropertyValue('--cv-accent')), '#1E6B4F');
          """#)
    }

    func testOnePageFitsOrReportsOverflow() async throws {
        try await check(#"""
          const item = (i) => `\n### 项目 ${i} · 负责人 | 2021.0${i % 9 + 1} - 2021.12\n\n- 第一条说明，写一点内容\n- 第二条说明，再写一点内容\n`;
          const make = (n, one) => source.replace('resume: classic', 'resume: classic' + (one ? '\none-page: true' : '')) + '\n' + Array.from({ length: n }, (_, i) => item(i)).join('');
          const size = () => parseFloat(root.style.getPropertyValue('--cv-size'));
          const layout = (text, edit) => { MarkPeak.render(text, '', edit, ++revision); return MarkPeak.sheets().count; };
          let n = 6;
          while (layout(make(n, false), false) === 1 && n < 30) n++;
          n += 1;
          expect('两页', String(layout(make(n, false), false)), '2');
          expect('默认字号', String(size()), '14');
          expect('放进一页', String(layout(make(n, true), false)), '1');
          expect('字号变小但不低于 9 磅', String(size() < 14 && size() >= 12), 'true');
          const bottom = root.lastElementChild.getBoundingClientRect().bottom + scrollY;
          expect('没有超出纸面', String(bottom <= 1123 - 43 && bottom > 900), 'true');
          expect('编辑时同样一页', String(layout(make(n, true), true)), '1');
          expect('内容少时适当放大', String(layout(make(0, true), false)) + (size() > 14), '1true');
          expect('放不下时分页', String(layout(make(30, true), false) > 1), 'true');
          expect('放不下时用最小字号', String(size()), '12');
          """#, arguments: ["source": Self.resume])
    }

    func testPagesBreakBetweenItems() async throws {
        try await check(#"""
          const text = source + '\n' + Array.from({ length: 14 }, (_, i) => `\n### 项目 ${i} | 2021.01 - 2021.12\n\n- 第一条\n- 第二条\n- 第三条\n`).join('');
          MarkPeak.render(text, '', false, ++revision);
          const info = MarkPeak.sheets();
          expect('分页数', String(info.count >= 2), 'true');
          for (const el of root.querySelectorAll('h1, h2, h3, li, :scope > p')) {
            const box = el.getBoundingClientRect();
            const page = Math.floor((box.top + scrollY) / info.step);
            const top = page * info.step + 48;
            if (box.top + scrollY < top - 1 || box.bottom + scrollY > page * info.step + 1123 - 44 + 1) throw new Error('跨页 ' + el.textContent);
          }
          for (const el of root.querySelectorAll('[data-mp-break]')) {
            const before = el.previousElementSibling?.previousElementSibling;
            if (before && /^H/.test(before.tagName)) throw new Error('标题留在页尾');
          }
          MarkPeak.setMode(true);
          expect('编辑时显示换页线', String(document.querySelectorAll('#cv-layer .mp-page-line').length >= 1), 'true');
          expect('编辑内容里没有占位', String(!!root.querySelector('.mp-gap, .mp-photo')), 'false');
          expect('源码不变', MarkPeak.editSnapshot(revision).markdown, text);
          """#, arguments: ["source": Self.resume])
    }

    func testBlocksTallerThanAPageContinueOnTheNext() async throws {
        try await check(#"""
          const lines = (n, make) => Array.from({ length: n }, (_, i) => make(i)).join('\n');
          const paragraph = '很长的一段话，'.repeat(380);
          for (const [name, body] of [
            ['表格', '| 名 | 值 |\n| --- | --- |\n' + lines(60, (i) => `| 名${i} | ${i} |`)],
            ['代码', '```js\n' + lines(90, (i) => (i % 9 ? `const v${i} = ${i};` : '')) + '\n```'],
            ['引用', '> | a |\n> | --- |\n' + lines(50, (i) => `> | ${i} |`) + '\n>\n> ' + paragraph],
            ['列表项', '- 短\n- ' + paragraph + '\n  - 子项'], ['段落', paragraph],
          ]) {
            const text = source + '\n### 清单 | 2021.01\n\n' + body + '\n\n末尾一段\n';
            MarkPeak.render(text, '', false, ++revision);
            const shown = root.textContent;
            MarkPeak.sheets();
            const info = MarkPeak.sheets(); // 重复排版结果不变
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
            const range = document.createRange();
            for (let n = walker.nextNode(); n; n = walker.nextNode()) {
              if (!n.data.trim() || n.parentElement.closest('.code-lang, .code-copy')) continue;
              range.selectNodeContents(n);
              for (const box of range.getClientRects()) {
                const page = Math.floor((box.top + scrollY) / info.step);
                const bottom = box.bottom + scrollY - page * info.step;
                if (box.height && (page >= info.count || bottom > 1123 - 40)) throw new Error(name + ' 有内容不在任何一页里：' + n.data.slice(0, 20));
              }
            }
            expect(name + '：文字不变', root.textContent, shown);
            const breaks = document.querySelectorAll('#cv-layer .mp-sheet').length - 1;
            MarkPeak.setMode(true);
            expect(name + '：编辑时换页线一致', String(document.querySelectorAll('#cv-layer .mp-page-line').length), String(breaks));
            expect(name + '：源码不变', MarkPeak.editSnapshot(revision).markdown, text);
          }
          MarkPeak.render(source + '\n| 名 | 值 |\n| --- | --- |\n' + lines(60, (i) => `| 名${i} | ${i} |`), '', false, ++revision);
          MarkPeak.sheets();
          expect('Word 里没有占位的行', String(MarkPeak.wordModel().find((b) => b.kind === 'table').rows.length), '61');
          expect('HTML 里没有占位', String(/mp-gap/.test((await MarkPeak.exportPage()).body)), 'false');
          """#, arguments: ["source": Self.resume])
    }

    func testRewriteCanBeUndone() async throws {
        try await check(#"""
          MarkPeak.render(source, '', true, ++revision);
          touch('第二条')();
          MarkPeak.finishVisualEdit(revision, -1);
          const typed = MarkPeak.editSnapshot(revision).markdown;
          MarkPeak.rewrite(typed.replace('resume: classic', 'resume: modern'));
          expect('样式生效', root.dataset.cv, 'modern');
          expect('保留之前的输入', String(written().includes('第二条改')), 'true');
          MarkPeak.undo();
          expect('撤销样式', written(), typed);
          expect('撤销后样式', root.dataset.cv, 'classic');
          """#, arguments: ["source": Self.resume])
    }
}

@MainActor
final class ResumeExportTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func session(_ markdown: String, mode: MarkdownSession.Mode = .preview) async throws -> MarkdownSession {
        _ = NSApplication.shared
        let session = MarkdownSession(templateURL: WebScriptTestCase.template)
        session.mode = mode
        session.attach(fileURL: directory.appendingPathComponent("我的简历.md"), markdown: markdown)
        for _ in 0..<200 where session.resume == nil { try await Task.sleep(for: .milliseconds(20)) }
        return session
    }

    private func photo() throws {
        let context = try ExportPage.bitmap(width: 300, height: 300)
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 300, height: 300))
        try ExportPage.png(XCTUnwrap(context.makeImage())).write(to: directory.appendingPathComponent("照 片.png"))
    }

    func testPDFMatchesPreviewAndTextIsSearchable() async throws {
        try photo()
        let text = ResumeLayoutTests.resume.replacingOccurrences(of: "resume: classic", with: "resume: modern\njob: 前端/全栈\nphoto: 照 片.png")
            + "\n" + (1...16).map { "\n### 项目 \($0) | 2021.01 - 2021.12\n\n- 工作内容和页面长度\n- [链接](https://example.com/\($0))\n" }.joined()
        let session = try await session(text, mode: .edit)
        let state = try XCTUnwrap(session.resume)
        XCTAssertEqual(state.name, "林小舟")
        XCTAssertEqual(state.fileName, "林小舟-前端 全栈")
        XCTAssertGreaterThan(state.pages, 1)
        let url = directory.appendingPathComponent("out.pdf")
        try await session.writePDF(to: url)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, state.pages)
        XCTAssertEqual(try XCTUnwrap(pdf.page(at: 0)).bounds(for: .mediaBox).width, 595.28, accuracy: 0.1)
        let content = try XCTUnwrap(pdf.string)
        XCTAssertTrue(content.contains("工作内容和页面长度"), String(content.prefix(200)))
        XCTAssertEqual(PDFTextRepair.plain(content), content)
        XCTAssertFalse(content.contains("1 / "))
        let links = (0..<pdf.pageCount).flatMap { pdf.page(at: $0)?.annotations ?? [] }.compactMap { ($0.action as? PDFActionURL)?.url?.absoluteString ?? $0.url?.absoluteString }
        XCTAssertEqual(links.filter { $0.hasPrefix("https://example.com/") }.count, 16)
        // 照片画在右上角
        let page = try XCTUnwrap(pdf.page(at: 0)).thumbnail(of: NSSize(width: 595, height: 842), for: .mediaBox)
        let bitmap = try XCTUnwrap(page.tiffRepresentation.flatMap(NSBitmapImageRep.init))
        let color = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide * 505 / 595, y: bitmap.pixelsHigh * 80 / 842)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(color.blueComponent, color.redComponent + 0.2)
    }

    func testLongTableAndCodeAreCompleteInPDF() async throws {
        let rows = (0..<70).map { "| row\($0)end | \($0) |" }.joined(separator: "\n")
        let code = (0..<90).map { "line\($0)end" }.joined(separator: "\n")
        let session = try await session(ResumeLayoutTests.resume + "\n| a | b |\n| --- | --- |\n\(rows)\n\n```\n\(code)\n```\n")
        let data = try await session.resumePDF()
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(pdf.pageCount, session.resume?.pages)
        let content = try XCTUnwrap(pdf.string)
        XCTAssertEqual((0..<70).filter { !content.contains("row\($0)end") }, [])
        XCTAssertEqual((0..<90).filter { !content.contains("line\($0)end") }, [])
    }

    func testOrdinaryPDFTextIsRepairedToo() async throws {
        let session = MarkdownSession(templateURL: WebScriptTestCase.template)
        session.attach(fileURL: directory.appendingPathComponent("普通.md"), markdown: "# 工作说明\n\n页面长度、日用、高手、小心、自言自语。")
        for _ in 0..<100 {
            if (try? await session.webView.evaluateJavaScript("!!document.querySelector('#content h1')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let url = directory.appendingPathComponent("plain.pdf")
        try await session.writePDF(to: url)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertTrue(pdf.string?.contains("页面长度、日用、高手、小心、自言自语") == true, pdf.string ?? "")
        XCTAssertEqual(pdf.outlineRoot?.child(at: 0)?.label, "工作说明")
        XCTAssertFalse(pdf.findString("工作说明", withOptions: []).isEmpty)
    }

    func testRepairLeavesUnknownFilesAlone() {
        for data in [Data(), Data("不是 PDF".utf8), Data("%PDF-1.4\nstartxref\n99999\n%%EOF".utf8)] { XCTAssertEqual(PDFTextRepair.repair(data), data) }
        XCTAssertEqual(PDFTextRepair.rewrite("2 beginbfrange\n<21><21><2f2f>\n<22><24><4e00>\nendbfrange"), "2 beginbfrange\n<21><21><5de5>\n<22><24><4e00>\nendbfrange")
        XCTAssertEqual(PDFTextRepair.rewrite("1 beginbfrange\n<21><22><2f2e>\nendbfrange"), "1 beginbfrange\n<21><22>[<5ddb><5de5>]\nendbfrange")
        XCTAssertEqual(PDFTextRepair.rewrite("1 beginbfchar\n<21><2ed3>\nendbfchar"), "1 beginbfchar\n<21><957f>\nendbfchar")
        XCTAssertEqual(PDFTextRepair.plain("⼯作⻚⾯⻓度"), "工作页面长度")
    }

    func testWordImagesAndPageKeepResumeLook() async throws {
        try photo()
        let session = try await session(ResumeLayoutTests.resume.replacingOccurrences(of: "resume: classic", with: "resume: classic\ncolor: \"#1E6B4F\"\nphoto: 照 片.png"))
        let docx = directory.appendingPathComponent("out.docx")
        try await session.writeWord(to: docx)
        let unpacked = directory.appendingPathComponent("docx")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", docx.path, unpacked.path]
        try unzip.run()
        unzip.waitUntilExit()
        XCTAssertNoThrow(try XMLDocument(contentsOf: unpacked.appendingPathComponent("word/styles.xml")))
        let xml = try String(contentsOf: unpacked.appendingPathComponent("word/document.xml"), encoding: .utf8)
        XCTAssertNoThrow(try XMLDocument(xmlString: xml))
        for part in ["<w:tab/>", "w:val=\"right\"", "<w:tblLayout w:type=\"fixed\"/>", "形象照", "w:jc w:val=\"center\"", "2022.03 - 至今"] { XCTAssertTrue(xml.contains(part), part) }
        XCTAssertTrue(try String(contentsOf: unpacked.appendingPathComponent("word/styles.xml"), encoding: .utf8).contains("1E6B4F"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unpacked.appendingPathComponent("word/media/photo.jpeg").path))

        let png = directory.appendingPathComponent("图.png")
        try await session.writeImages(to: png)
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: png)))
        XCTAssertEqual(image.pixelsWide, 1985)
        XCTAssertEqual(image.pixelsHigh, 2808, accuracy: 1)

        let page = directory.appendingPathComponent("out.html")
        let error = await withCheckedContinuation { done in session.writeHTML(to: page) { done.resume(returning: $0) } }
        XCTAssertNil(error)
        let html = try String(contentsOf: page, encoding: .utf8)
        for part in ["class=\"markpeak mp-cv\" data-cv=\"classic\" data-cv-photo", "--cv-accent: #1E6B4F", "@page { size: A4", "class=\"mp-photo\"", "data:image/png;base64"] { XCTAssertTrue(html.contains(part), part) }
        XCTAssertFalse(html.contains(directory.lastPathComponent))
    }

    func testPhotoOutsideFolderIsCopied() async throws {
        let other = directory.appendingPathComponent("别处", isDirectory: true), folder = directory.appendingPathComponent("简历", isDirectory: true)
        for url in [other, folder] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try photo()
        let source = other.appendingPathComponent("a.png")
        try FileManager.default.moveItem(at: directory.appendingPathComponent("照 片.png"), to: source)
        let session = try await session(ResumeLayoutTests.resume)
        var written = ""
        session.onEdit = { written = $0 }
        session.usePhoto(source, in: folder)
        for _ in 0..<100 where written.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let path = try XCTUnwrap(FrontMatter.value("photo", in: written))
        XCTAssertTrue(path.hasPrefix("assets/形象照-"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path))
    }
}

final class ResumeToolsTests: XCTestCase {
    func testFrontMatterEditing() {
        let text = "---\ntitle: x\nresume: classic # 样式\n---\n\n# 甲\n"
        XCTAssertEqual(FrontMatter.setting([("color", "#1F4E8C"), ("resume", "modern")], in: text), "---\ntitle: x\nresume: modern\ncolor: \"#1F4E8C\"\n---\n\n# 甲\n")
        XCTAssertEqual(FrontMatter.setting([("resume", "classic")], in: "# 甲\n"), "---\nresume: classic\n---\n\n# 甲\n")
        XCTAssertEqual(FrontMatter.setting([("resume", nil)], in: "---\nresume: classic\n---\n\n# 甲\n"), "# 甲\n")
        XCTAssertEqual(FrontMatter.setting([("resume", nil)], in: "# 甲\n"), "# 甲\n")
        // 开头的分割线不是文首信息
        XCTAssertEqual(FrontMatter.setting([("resume", "classic")], in: "---\n\n正文\n\n---\n"), "---\nresume: classic\n---\n\n---\n\n正文\n\n---\n")
        XCTAssertEqual(FrontMatter.value("color", in: "---\ncolor: \"#1F4E8C\"\n---\n"), "#1F4E8C")
        XCTAssertEqual(FrontMatter.value("color", in: "---\ncolor: \"#1F4E8C\"   # 主题色\nbase: 简历.md  # 主简历\n---\n"), "#1F4E8C")
        XCTAssertEqual(FrontMatter.value("base", in: "---\ncolor: \"#1F4E8C\"   # 主题色\nbase: 简历.md  # 主简历\n---\n"), "简历.md")
        XCTAssertNil(FrontMatter.value("color", in: "正文"))
        // 引号里的 # 是内容
        let quoted = FrontMatter.setting([("photo", "证件照 #2.jpg"), ("job", "前端 # 二组")], in: "# 甲\n")
        XCTAssertEqual(quoted, "---\nphoto: \"证件照 #2.jpg\"\njob: \"前端 # 二组\"\n---\n\n# 甲\n")
        XCTAssertEqual(FrontMatter.value("photo", in: quoted), "证件照 #2.jpg")
        XCTAssertEqual(FrontMatter.value("job", in: quoted.replacingOccurrences(of: "二组\"", with: "二组\"  # 说明")), "前端 # 二组")
        for (line, wanted) in [("job: 甲 # 乙", "甲"), ("job: # 只有注释", ""), ("job: 'it's' # x", "it's"), ("job: \"没有收尾 # x", "\"没有收尾"), ("job: \"\"", ""), ("job: C# 工程师", "C# 工程师")] {
            XCTAssertEqual(FrontMatter.value("job", in: "---\n\(line)\n---\n"), wanted, line)
        }
    }

    private func messages(_ source: String, today: String = "2026-12-22") -> [String] {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd"
        return ResumeCheck.run(source, today: format.date(from: today)!).map(\.message)
    }

    private let good = """
        ---
        resume: classic
        ---

        # 林小舟

        上海 · 138 0000 1234 · lin@mail.com

        ## 工作经历

        ### 云帆科技 | 2022.03 - 至今

        - 用 TypeScript 和 Node.js 开发，见 [github.com/lin](https://github.com/lin)
        - 首屏从 4.2 秒降到 1.6 秒

        ### 星河网络 | 2019.07 - 2022.02

        - 第三条
        """

    func testCleanResumeHasNoIssues() {
        XCTAssertEqual(messages(good), [])
    }

    func testChecksFindProblems() {
        XCTAssertEqual(messages(good.replacingOccurrences(of: "138 0000 1234", with: "").replacingOccurrences(of: "lin@mail.com", with: "")), ["页头没有找到邮箱", "页头没有找到手机号"])
        XCTAssertTrue(messages(good.replacingOccurrences(of: "# 林小舟", with: "林小舟")).contains { $0.contains("没有写姓名") })
        XCTAssertEqual(messages(good.replacingOccurrences(of: "2019.07 - 2022.02", with: "2019/7 - 2022.02")), ["日期写法不统一：2019/7 → 2019.07"])
        XCTAssertTrue(messages(good.replacingOccurrences(of: "2019.07 - 2022.02", with: "2022.07 - 2022.02")).contains { $0.contains("结束时间早于开始时间") })
        XCTAssertTrue(messages(good.replacingOccurrences(of: "2019.07 - 2022.02", with: "2023.07 - 2024.02")).contains { $0.contains("倒序") })
        XCTAssertTrue(messages(good.replacingOccurrences(of: "2022.03 - 至今", with: "2027.03 - 至今")).contains { $0.contains("还没到") })
        XCTAssertEqual(messages(good.replacingOccurrences(of: "TypeScript 和 Node.js", with: "Typescript 和 node.js、github")), ["写法不规范：github → GitHub", "写法不规范：Typescript → TypeScript", "写法不规范：node.js → Node.js"])
        XCTAssertTrue(messages(good.replacingOccurrences(of: "首屏从 4.2 秒降到 1.6 秒", with: String(repeating: "很长的一条", count: 20))).contains { $0.contains("偏长") })
        // 英文简历里的普通单词不误报
        XCTAssertEqual(messages(good.replacingOccurrences(of: "第三条", with: "I excel at quick, swift reactions")), [])
    }

    func testTemplatesAreFlaggedUntilFilled() {
        for template in ResumeTemplate.allCases {
            let found = messages(template.text)
            XCTAssertGreaterThan(found.filter { $0.contains("模板内容") }.count, 8, template.title)
            XCTAssertFalse(found.filter { !$0.contains("模板内容") }.contains { $0.contains("日期写法") || $0.contains("倒序") || $0.contains("还没到") }, "\(template.title) \(found)")
        }
    }

    func testFixesOnlyTouchReportedText() {
        let source = good.replacingOccurrences(of: "用 TypeScript 和", with: "用 github、Typescript 和").replacingOccurrences(of: "2019.07 -", with: "2019-7 -")
        let issues = ResumeCheck.run(source)
        let fixed = ResumeCheck.applying(issues, to: source)
        XCTAssertEqual(fixed, good.replacingOccurrences(of: "用 TypeScript 和", with: "用 GitHub、TypeScript 和"))
        XCTAssertTrue(fixed.contains("(https://github.com/lin)"))
        XCTAssertTrue(ResumeCheck.run(fixed).allSatisfy { $0.fix == nil })
    }

    func testFixesDoNotTouchOtherWords() {
        for (line, wanted) in [("熟悉 rapid api 开发", "熟悉 rapid API 开发"), ("熟悉 swiftui、swift", "熟悉 swiftui、Swift"), ("熟悉 xhtml、html", "熟悉 xhtml、HTML"),
                               ("了解 vuex 和 vue", "了解 vuex 和 Vue"), ("用过 mysql、sql", "用过 MySQL、SQL"), ("用 javascript-api 和 api", "用 javascript-api 和 API")] {
            let source = "# 甲\n\n## 技能\n\n- \(line)\n"
            let issues = ResumeCheck.run(source).filter { $0.fix != nil }
            XCTAssertEqual(ResumeCheck.applying(issues, to: source), source.replacingOccurrences(of: line, with: wanted))
            // 逐条修正的结果和一起修正相同
            XCTAssertEqual(issues.reduce(source) { ResumeCheck.applying([$1], to: $0) }, source.replacingOccurrences(of: line, with: wanted))
            XCTAssertEqual(issues.reversed().reduce(source) { ResumeCheck.applying([$1], to: $0) }, source.replacingOccurrences(of: line, with: wanted))
        }
        let dates = "### 甲 | 2021.10 - 2021.1\n\n### 乙 | 2020.01-2020.03\n\n### 丙 | 2019.01-2019.03\n"
        let fix = ResumeIssue.Fix(from: "2021.1", to: "2021.01")
        XCTAssertEqual(ResumeCheck.applying([ResumeIssue(level: .problem, line: 0, message: "", fix: fix)], to: dates), dates.replacingOccurrences(of: "2021.1\n", with: "2021.01\n"))
    }

    func testVersionsAreCreatedListedAndCompared() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let main = folder.appendingPathComponent("简历.md")
        try Data(good.utf8).write(to: main)
        try Data("# 无关".utf8).write(to: folder.appendingPathComponent("笔记.md"))
        let first = try ResumeVersions.create(from: good, file: main, base: "", job: " 前端/全栈 ")
        XCTAssertEqual(first.lastPathComponent, "简历-前端 全栈.md")
        XCTAssertThrowsError(try ResumeVersions.create(from: good, file: main, base: "", job: "前端/全栈"))
        XCTAssertThrowsError(try ResumeVersions.create(from: good, file: main, base: "", job: "  "))
        // 从岗位版本再复制，仍归到同一份主简历
        let text = try String(contentsOf: first, encoding: .utf8)
        let second = try ResumeVersions.create(from: text, file: first, base: "简历.md", job: "架构师")
        XCTAssertEqual(second.lastPathComponent, "简历-架构师.md")
        let all = ResumeVersions.all(for: second, base: "简历.md")
        XCTAssertEqual(all.map(\.title), ["主简历", "架构师", "前端/全栈"].sorted { $0 == "主简历" || ($1 != "主简历" && $0.localizedStandardCompare($1) == .orderedAscending) })
        XCTAssertEqual(all.first?.url.lastPathComponent, "简历.md")
        XCTAssertTrue(ResumeVersions.compare(good, text).allSatisfy { $0.kind == .same || $0.kind == .skipped })
        let changed = ResumeVersions.compare(good, text.replacingOccurrences(of: "- 第三条", with: "- 改过的一条\n- 新增一条"))
        XCTAssertEqual(changed.filter { $0.kind == .removed }.map(\.text), ["- 第三条"])
        XCTAssertEqual(changed.filter { $0.kind == .added }.map(\.text), ["- 改过的一条", "- 新增一条"])
        XCTAssertTrue(changed.contains { $0.kind == .same && $0.text.contains("星河网络") })
    }

    func testNewDocumentTakesTemplateOnce() {
        EditableTextDocument.useTemplate("模板")
        XCTAssertEqual(EditableTextDocument.blank().text, "模板")
        XCTAssertEqual(EditableTextDocument.blank().text, "")
    }
}
