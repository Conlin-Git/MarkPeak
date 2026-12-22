import WebKit
import XCTest
@testable import MarkPeak

/// 可视区的输入、撤销、粘贴，以及中文排版相关的解析与写回。
@MainActor
final class VisualEditingTests: WebScriptTestCase {
    func testCompositionIsWrittenOnceAndUndoneInOneStep() async throws {
        try await check(#"""
          const source = '开头\n';
          MarkPeak.render(source, '', true, ++revision);
          const posts = [];
          const n = textNode('开头');
          const wait = async (ms) => {
            const channel = new MessageChannel();
            const until = performance.now() + ms;
            while (performance.now() < until) await new Promise((resolve) => { channel.port1.onmessage = resolve; channel.port2.postMessage(0); });
          };
          const current = () => MarkPeak.editSnapshot(revision);
          root.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
          for (const text of ['n', 'ni', 'ni h', 'ni hao']) {
            n.data = '开头' + text;
            await wait(120);
            expect('组字中不写回', current().markdown, source);
          }
          n.data = '开头你好';
          root.dispatchEvent(new CompositionEvent('compositionend', { bubbles: true }));
          for (let i = 0; i < 40 && current().markdown === source; i++) await wait(50);
          expect('选定后写回', current().markdown, '开头你好\n');
          MarkPeak.undo();
          expect('一步撤销', current().markdown, source);
          MarkPeak.redo();
          expect('重做', current().markdown, '开头你好\n');
          """#)
    }

    func testContinuousTypingIsOneUndoStep() async throws {
        try await check(#"""
          let text = edit('甲\n\n乙\n', () => caret('甲'));
          for (const c of ['一', '二', '三']) { type(c); written(); }
          expect('输入', written(), '甲一二三\n\n乙\n');
          for (let i = 0; i < 2; i++) { document.execCommand('delete'); written(); }
          caret('乙');
          type('丁');
          written();
          MarkPeak.undo();
          expect('撤销另一处输入', written(), '甲一\n\n乙\n');
          MarkPeak.undo();
          expect('连续删除一步撤销', written(), '甲一二三\n\n乙\n');
          MarkPeak.undo();
          expect('连续输入一步撤销', written(), '甲\n\n乙\n');
          """#)
    }

    func testMenuUndoSharesTheEditorHistory() async throws {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: Self.template)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = session.webView
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        session.mode = .edit
        session.attach(fileURL: nil, markdown: "第一段\n\n第二段\n")
        var text = ""
        session.onEdit = { text = $0 }
        func wait(_ label: String, _ ready: () async throws -> Bool) async throws {
            for _ in 0..<150 {
                if (try? await ready()) == true { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail("\(label)：\(text.debugDescription)")
        }
        try await wait("加载") {
            try await session.webView.evaluateJavaScript("document.querySelectorAll('#content[contenteditable] > p').length > 1") as? Bool == true
        }
        window.makeFirstResponder(session.webView)
        _ = try await session.webView.evaluateJavaScript("""
            document.getElementById('content').focus();
            getSelection().collapse(document.querySelector('#content > p').firstChild, 3);
            document.execCommand('insertText', false, '甲'); 1
            """)
        try await wait("输入") { text == "第一段甲\n\n第二段\n" }
        session.format("ul")
        try await wait("设为列表") { text == "- 第一段甲\n\n第二段\n" }
        session.undoFromMenu(redo: false)
        try await wait("先撤销列表") { text == "第一段甲\n\n第二段\n" }
        session.undoFromMenu(redo: false)
        try await wait("再撤销输入") { text == "第一段\n\n第二段\n" }
        session.undoFromMenu(redo: true)
        session.undoFromMenu(redo: true)
        try await wait("重做") { text == "- 第一段甲\n\n第二段\n" }
    }

    func testPastedRichTextKeepsBlocksAndStyledEmphasis() async throws {
        try await check(#"""
          const paste = (html, plain) => edit('x\n', () => {
            caret('x');
            const data = new DataTransfer();
            if (html) data.setData('text/html', html);
            data.setData('text/plain', plain);
            root.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: data }));
          });
          expect('Google 文档', paste('<meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-1"><h1><span style="font-weight:700">标题</span></h1>'
            + '<p><span style="font-weight:400">第一段</span></p><p><span style="font-weight:700">第二</span><span style="font-weight:700">段</span><span> 与 </span>'
            + '<span style="font-style:italic">斜体</span></p></b>', '标题'), 'x\n\n# 标题\n\n第一段\n\n**第二段** 与 *斜体*\n');
          expect('整段同一样式不算强调', paste('<span style="font-weight: 700; font-size: 32px">标题文字</span>', '标题文字'), 'x标题文字\n');
          expect('标签粗体', paste('<p><b>重点</b>普通</p>', '重点普通'), 'x**重点**普通\n');
          expect('纯文本里的泛型', paste('', 'Map<String, Integer> 与 List<T> 完'), 'xMap\\<String, Integer> 与 List\\<T> 完\n');
          """#)
    }

    func testEmphasisNextToChinesePunctuation() async throws {
        try await check(#"""
          const html = (source) => { MarkPeak.render(source, '', false, ++revision); return root.innerHTML.replace(/ data-[\w-]+="[^"]*"/g, '').trim(); };
          expect('预览', html('**注意：**请先备份。他说**“你好”**然后走了，~~（旧）~~新'),
            '<p><strong>注意：</strong>请先备份。他说<strong>“你好”</strong>然后走了，<s>（旧）</s>新</p>');
          expect('原有规则不变', html('a * b * c，2*3*4，snake_case_name，**a**b'), '<p>a * b * c，2<em>3</em>4，snake_case_name，<strong>a</strong>b</p>');
          const bold = (source, from, to) => edit(source, () => {
            const n = root.querySelector('p').firstChild;
            getSelection().setBaseAndExtent(n, from, n, to);
            MarkPeak.format('bold');
          });
          // 标点写在标记外面，GitHub 等按标准解析的工具也能显示粗体
          expect('冒号', bold('注意：请先备份\n', 0, 3), '**注意**：请先备份\n');
          expect('引号', bold('他说“你好”然后走\n', 2, 6), '他说“**你好**”然后走\n');
          expect('句尾不用移动', bold('请注意！\n', 1, 4), '请**注意！**\n');
          keeps('已有写法不改动', '**注意：**请先备份\n', '备份');
          """#)
    }

    func testLeadingRuleIsNotMistakenForFrontMatter() async throws {
        try await check(#"""
          const shown = (source) => { MarkPeak.render(source, '', false, ++revision); root.querySelector('.mp-front')?.remove(); return root.innerText.replace(/\s+/g, ' ').trim(); };
          expect('分割线', shown('---\n\n第一段\n\n---\n\n第二段'), '第一段 第二段');
          expect('分割线后紧跟正文', shown('---\n第一段\n\n---\n\n第二段'), '第一段 第二段');
          expect('front matter', shown('---\ntitle: 标题\ntags:\n  - a\n---\n\n正文'), '正文');
          expect('带注释', shown('---\r\n# 注释\r\n标题: x\r\n---\r\n正文'), '正文');
          keeps('分割线开头的文稿', '---\n\n第一段\n\n---\n\n第二段\n', '第二段');
          """#)
    }

    func testOnlyRealAddressesBecomeLinks() async throws {
        try await check(#"""
          MarkPeak.render('见 README.md、main.rs、app.py，访问 www.example.com/a 与 https://x.com 或 me@x.com', '', false, ++revision);
          expect('链接', [...root.querySelectorAll('a')].map((a) => a.getAttribute('href')).join(' '),
            'http://www.example.com/a https://x.com mailto:me@x.com');
          """#)
    }

    func testHeadingAnchorsFollowGitHubAndAcceptOldLinks() async throws {
        try await check(#"""
          MarkPeak.render('## 安装 & 配置\n\n## Q & A\n\n## Q & A', '', false, ++revision);
          expect('锚点', [...root.querySelectorAll('h2')].map((h) => h.id).join(' '), '安装--配置 q--a q--a-1');
          let reached = [];
          Element.prototype.scrollIntoView = function () { reached.push(this.id); };
          for (const id of ['安装--配置', '安装-配置', 'q-a', '没有']) MarkPeak.jump(id);
          expect('跳转', reached.join(' '), '安装--配置 安装--配置 q--a');
          """#)
    }

    func testAddressesAndIndentationKeepTheirSpelling() async throws {
        try await check(#"""
          const split = (needle) => () => { caret(needle); document.execCommand('insertParagraph'); };
          expect('中文链接', edit('开头 [文档](./中文.md) ![图](图片.png) https://example.com/中文 <https://x.com/页>完\n', split('开头')),
            '开头\n\n[文档](./中文.md) ![图](图片.png) https://example.com/中文 <https://x.com/页>完\n');
          expect('全角缩进', edit('　　第一行\n　　第二行 尾\n', split('第二行')), '　　第一行\n　　第二行\n\n尾\n');
          """#)
    }

    func testCodeBlockConversionKeepsLines() async throws {
        try await check(#"""
          const convert = (source, change) => edit(source, () => { change(); MarkPeak.format('codeblock'); });
          expect('手动换行', convert('甲\n', () => { caret('甲'); document.execCommand('insertLineBreak'); type('乙'); }), '```\n甲\n乙\n```\n');
          expect('已有硬换行', convert('甲  \n乙\n', () => caret('乙')), '```\n甲\n乙\n```\n');
          """#)
    }

    func testReturnContinuesTasksAndEndsOnEmptyOne() async throws {
        try await check(#"""
          const enter = () => root.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
          let text = edit('- [ ] 甲\n- [x] 乙\n\n尾\n', () => { caret('乙'); if (enter()) throw new Error('应接管回车'); type('丙'); });
          expect('新任务', text, '- [ ] 甲\n- [x] 乙\n- [ ] 丙\n\n尾\n');
          text = edit('- [x] 甲乙\n', () => { caret('甲'); enter(); });
          expect('从中间拆开', text, '- [x] 甲\n- [ ] 乙\n');
          text = edit('- [ ] 甲\n', () => { caret('甲'); enter(); enter(); type('正文'); });
          expect('空任务结束列表', text, '- [ ] 甲\n\n正文\n');
          """#)
    }

    func testUndoPutsCaretAtTheChange() async throws {
        try await check(#"""
          const offset = () => {
            const range = document.createRange();
            range.selectNodeContents(root);
            range.setEnd(getSelection().anchorNode, getSelection().anchorOffset);
            return range.toString().replace(/\n/g, '').length;
          };
          for (const [source, needle, wanted] of [['首段\n\n一二**三四**五六七八\n\n尾', '三', 5], ['- 甲乙丙\n- 丁戊己\n', '丁', 4], ['> 引用 [链接](a.md) 文字\n', '链', 4]]) {
            edit(source, () => { caret(needle); type('改'); });
            MarkPeak.undo();
            expect(source, String(offset()), String(wanted));
            MarkPeak.redo();
            expect(source + ' 重做', String(offset()), String(wanted + 1));
          }
          """#)
    }

    func testFormulaIsFoundOnceAndDiagramHasBackdrop() async throws {
        try await check(#"""
          MarkPeak.render('公式 $E=1$\n\n```mermaid\ngraph TD\nA-->B\n```', '', false, ++revision);
          const channel = new MessageChannel();
          const until = performance.now() + 8000;
          while (!root.querySelector('.mp-diagram svg') && performance.now() < until)
            await new Promise((resolve) => { channel.port1.onmessage = resolve; channel.port2.postMessage(0); });
          if (!root.querySelector('.mp-diagram svg')) throw new Error('图表没有底色容器');
          expect('公式只计一次', String(MarkPeak.find('E').count), '1');
          """#)
    }
}
