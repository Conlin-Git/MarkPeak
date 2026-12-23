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

    func testEmptyNestedItemDoesNotChangeTheLineAbove() async throws {
        try await check(#"""
          const clear = (needle) => () => { getSelection().selectAllChildren(textNode(needle).parentElement); document.execCommand('delete'); };
          // 重新打开后仍是列表：上一行没有变成标题，也没有并进编号
          const reopen = (name, text, items) => {
            MarkPeak.render(text, '', true, ++revision);
            expect(name + '：没有标题', String(!!root.querySelector('h1, h2')), 'false');
            expect(name + '：列表项', JSON.stringify(Array.from(root.querySelectorAll('li'), (li) => li.textContent.replace(/\s+/g, ''))), JSON.stringify(items));
          };
          for (const [name, source, wanted, items] of [
            ['第一项', '- 乙\n  - x\n  - 丙\n', '- 乙\n\n  -\n  - 丙\n', ['乙丙', '', '丙']],
            ['唯一项', '* 乙\n  * x\n* 丁\n', '* 乙\n\n  -\n* 丁\n', ['乙', '', '丁']],
            ['有序', '1. 乙\n   1. x\n   2. 丙\n', '1. 乙\n\n   1.\n   2. 丙\n', ['乙丙', '', '丙']],
            ['引用里', '> - 乙\n>   - x\n', '> - 乙\n>\n>   -\n', ['乙', '']],
            ['不在文字下面时不加空行', '- 乙\n  - 甲\n  - x\n', '- 乙\n  - 甲\n  -\n', ['乙甲', '甲', '']],
          ]) {
            const text = edit(source, clear('x'));
            expect(name, text, wanted);
            reopen(name, text, items);
          }
          // 上一项也是空的：空行会让它们断开
          const nested = edit('- 甲\n- 乙\n- 丙\n', () => { clear('乙')(); clear('丙')(); document.execCommand('indent'); });
          expect('上一项也是空的', nested, '- 甲\n-\n  -\n');
          reopen('上一项也是空的', nested, ['甲', '', '']);
          const text = edit('- 乙\n', () => { caret('乙'); document.execCommand('insertParagraph'); document.execCommand('indent'); });
          expect('回车后缩进', text, '- 乙\n\n  -\n');
          type('新');
          expect('输入后恢复紧凑', written(), '- 乙\n  - 新\n');
          """#)
    }

    func testListsKeepTheirShapeAfterReopening() async throws {
        try await check(#"""
          const select = (needle) => { const n = textNode(needle); const r = document.createRange(); r.setStart(n, n.data.indexOf(needle)); r.setEnd(n, n.data.indexOf(needle) + needle.length); getSelection().removeAllRanges(); getSelection().addRange(r); };
          const clear = (needle) => { select(needle); document.execCommand('delete'); };
          const shape = () => { const f = (el) => Array.from(el.children, (n) => (/^(?:UL|OL|LI|HR|INPUT|H\d)$/.test(n.tagName) ? `${n.tagName}(${f(n)})` : f(n))).join(''); return f(root); };
          const reopen = (name, text, wanted) => { MarkPeak.render(text, '', true, ++revision); expect(name + '：重开', shape(), wanted); };
          // 清空带子列表的任务
          let text = edit('- [ ] 乙\n  - x\n- 丙\n', () => clear('乙'));
          expect('空任务', text, '- [ ]\n  - x\n- 丙\n');
          reopen('空任务', text, 'UL(LI(INPUT()UL(LI()))LI())');
          text = edit('- [x] 乙\n  - x\n', () => { clear('x'); clear('乙'); });
          reopen('空任务和空子项', text, 'UL(LI(INPUT()UL(LI())))');
          // 取消缩进后列表项直接留在外层
          text = edit('- [x] 乙\n  - x\n  - 丁\n- 丙\n', () => { select('x'); document.execCommand('outdent'); clear('乙'); });
          expect('外层的列表项', String(/\[x\] -/.test(text)), 'false');
          // 三层空项不能连成分割线
          text = edit('- 甲\n  - 乙\n    - 丙\n', () => { clear('丙'); clear('乙'); clear('甲'); });
          expect('三层空项', text, '-\n  - -\n');
          reopen('三层空项', text, 'UL(LI(UL(LI(UL(LI())))))');
          // 删掉中间的段落后仍是两个列表，编号不接到一起
          const drop = (needle) => () => textNode(needle).parentElement.remove();
          for (const [name, source, wanted] of [
            ['有序', '1. 甲\n2. 乙\n\n中\n\n1. 丙\n   1. 丁\n2. 戊\n', '1. 甲\n2. 乙\n\n1) 丙\n   1. 丁\n2) 戊\n'],
            ['无序', '* 甲\n\n中\n\n* 丙\n  * 丁\n', '* 甲\n\n- 丙\n  * 丁\n'],
            ['标记本来不同', '- 甲\n\n中\n\n* 丙\n', '- 甲\n\n* 丙\n'],
          ]) {
            text = edit(source, drop('中'));
            expect(name, text, wanted);
            const live = shape();
            reopen(name, text, live);
          }
          // 换过标记之后继续编辑，不会改回去
          text = edit('- 甲\n\n中\n\n- 丙\n- 丁\n', drop('中'));
          caret('丙'); type('一'); written(); type('二');
          expect('继续编辑', written(), '- 甲\n\n* 丙一二\n* 丁\n');
          MarkPeak.undo(); MarkPeak.undo();
          expect('撤销', written(), '- 甲\n\n中\n\n- 丙\n- 丁\n');
          // 原本就由引用定义隔开的列表不改动
          keeps('原本相邻', '- 甲\n\n[r]: https://a.com\n\n- 丙\n', '丙');
          """#)
    }

    func testCommandKeyWritesPendingInputAtOnce() async throws {
        try await check(#"""
          const press = (key) => root.dispatchEvent(new KeyboardEvent('keydown', { key, metaKey: true, bubbles: true, cancelable: true }));
          const saved = () => MarkPeak.editSnapshot(revision).markdown;
          MarkPeak.render('甲\n', '', true, ++revision);
          caret('甲');
          type('乙');
          expect('80 毫秒内还没写回', saved(), '甲\n');
          if (!press('Meta')) throw new Error('不应拦截 ⌘');
          expect('按下 ⌘ 立即写回', saved(), '甲乙\n');
          press('Meta');
          expect('没有新输入时不变', JSON.stringify(MarkPeak.editSnapshot(revision)), JSON.stringify({ markdown: '甲乙\n', sequence: 1 }));
          MarkPeak.undo();
          expect('撤销', saved(), '甲\n');
          // 组字中的拼音不写进文稿
          caret('甲');
          root.dispatchEvent(new CompositionEvent('compositionstart', { bubbles: true }));
          type('yi');
          press('Meta');
          expect('组字中不写回', saved(), '甲\n');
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

    func testAdjacentAndNestedMarksAreJoined() async throws {
        try await check(#"""
          const cut = (from, a, to, b) => () => { getSelection().setBaseAndExtent(textNode(from), a, textNode(to), b); document.execCommand('delete'); };
          const paste = (html) => {
            const data = new DataTransfer();
            data.setData('text/html', html);
            root.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: data }));
          };
          const joins = (name, source, change, wanted) => {
            expect(name, edit(source, change), wanted);
            const page = root.textContent.trim();
            MarkPeak.render(wanted, '', true, ++revision);
            expect(name + '：重新打开后一致', root.textContent.trim(), page);
          };
          joins('行内代码', '用 `npm` 或 `yarn` 安装\n', cut('npm', 3, 'yarn', 0), '用 `npmyarn` 安装\n');
          joins('粗体', '前 **甲一** 中 **乙二** 后\n', cut('甲一', 2, '乙二', 0), '前 **甲一乙二** 后\n');
          joins('斜体与删除线', '*甲* 中 *乙*，~~丙~~ 中 ~~丁~~\n', () => { cut('甲', 1, '乙', 0)(); cut('丙', 1, '丁', 0)(); }, '*甲乙*，~~丙丁~~\n');
          joins('粗体里的行内代码', '**甲 `a`** 中 **`b` 乙**\n', cut('a', 1, 'b', 0), '**甲 `ab` 乙**\n');
          joins('代码后半段再设为代码', '返回 `a.url` 是空值\n', () => { getSelection().setBaseAndExtent(textNode('是空值'), 0, textNode('是空值'), 2); MarkPeak.format('code'); }, '返回 `a.url 是`空值\n');
          joins('粗体里粘贴粗体', '它**不会**停\n', () => { caret('不会', 1); paste('<b>粗</b>字'); }, '它**不粗**字**会**停\n');
          keeps('嵌套强调', '**甲 __乙__ 丙** *丁 _戊_* <b>己 **庚**</b> 辛\n', '甲');
          keeps('粗体与斜体相邻', '**甲***乙* ***丙*** `a`<!-- x -->`b`\n', '乙');
          """#)
    }

    func testHeadingAndQuoteLeaveCodeAndTablesWhole() async throws {
        try await check(#"""
          const solid = '```js title="a"\n甲\n乙\n```\n\n| a   | b |\n|:----|---|\n| 1   | 2 |';
          const source = '前文\n\n' + solid + '\n\n    缩进\n\n后文\n';
          const across = (from, to, command, text = source) => edit(text, () => {
            getSelection().setBaseAndExtent(textNode(from), 0, textNode(to), 2);
            MarkPeak.format(command);
          });
          expect('标题', across('前文', '后文', 'h2'), source.replace('前文', '## 前文').replace('后文', '## 后文'));
          expect('选区保留', getSelection().toString().replace(/\s+/g, ''), '前文甲乙ab12缩进后文');
          MarkPeak.format('h2');
          expect('再按一次恢复正文', written(), source);
          MarkPeak.undo();
          expect('撤销', written(), source.replace('前文', '## 前文').replace('后文', '## 后文'));
          MarkPeak.undo();
          expect('撤销到原文', written(), source);
          expect('标题改正文', across('前文', '甲', 'p', source.replace('前文', '# 前文')), source);
          expect('引用', across('前文', '后文', 'quote'), source.trimEnd().split('\n').map((line) => (line ? '> ' + line : '>')).join('\n')
            .replace('| a   | b |', '| a | b |').replace('|:----|---|', '| :--- | --- |').replace('| 1   | 2 |', '| 1 | 2 |').replace('>     缩进', '> ```\n> 缩进\n> ```') + '\n');
          expect('光标在表格旁', edit(source, () => { caret('2'); getSelection().modify('move', 'forward', 'character'); MarkPeak.format('h1'); }), source);
          // 没有跨到代码块和表格时照旧
          const plain = '甲甲\n\n乙乙\n\n| 丙 |\n| --- |\n| 丁 |\n';
          expect('一段标题', across('乙乙', '乙乙', 'h3', plain), plain.replace('乙乙', '### 乙乙'));
          expect('一段引用', across('乙乙', '乙乙', 'quote', plain), plain.replace('乙乙', '> 乙乙'));
          expect('单元格内', edit(plain, () => { caret('丁'); MarkPeak.format('h2'); }), plain);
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

    func testPastingLinesIntoCodeBlockKeepsEveryLine() async throws {
        try await check(#"""
          const paste = (text) => {
            const data = new DataTransfer();
            data.setData('text/plain', text);
            root.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: data }));
          };
          const source = '前\n\n```js title="a"\nlet a = 1;\nlet b = 2;\nlet c = 3;\n```\n\n后\n';
          const text = edit(source, () => { caret('let a = 1;'); paste('// 一\r\n\t<b>&amp;\n// 三'); });
          expect('中间粘贴', text, source.replace('1;', '1;// 一\n\t<b>&amp;\n// 三'));
          type('尾');
          expect('光标在粘贴内容之后', written(), text.replace('// 三', '// 三尾'));
          MarkPeak.undo();
          MarkPeak.undo();
          expect('一步撤销粘贴', written(), source);
          MarkPeak.redo();
          expect('重做', written(), text);
          expect('替换选中的几行', edit(source, () => {
            const n = textNode('let a');
            getSelection().setBaseAndExtent(n, 4, n, n.data.indexOf('b = 2'));
            paste('x\ny ');
          }), source.replace('a = 1;\nlet ', 'x\ny '));
          expect('单行', edit(source, () => { caret('let b'); paste('2'); }), source.replace('let b', 'let b2'));
          // 收尾的围栏不能被替换掉，否则后文会并进代码块
          const inEmpty = (name, empty, wanted) => expect(name, edit(empty, () => { getSelection().collapse(root.querySelector('pre code'), 0); paste('一\n二'); }), wanted);
          inEmpty('空代码块', '前\n\n```js\n```\n\n后\n', '前\n\n```js\n一\n二\n```\n\n后\n');
          inEmpty('只有空行的代码块', '```\n\n```\n后\n', '```\n一\n二\n```\n后\n');
          expect('空代码块里输入', edit('```\n```\n\n后\n', () => { getSelection().collapse(root.querySelector('pre code'), 0); type('一'); }), '```\n一\n```\n\n后\n');
          // 拖入多行文字时 WebKit 会把代码块拆成几个 <pre>
          expect('拆开的代码块', edit(source, () => { caret('let a = 1;'); type('一\n二\n三'); }), source.replace('1;', '1;一\n二\n三'));
          expect('拆开后转为正文', edit('```\na\nb\n```\n', () => { caret('a'); type('一\n二'); caret('二'); MarkPeak.format('codeblock'); }), 'a一\n\n二\n\nb\n');
          const lines = Array.from({ length: 4000 }, (_, i) => 'let v' + i + ' = ' + i + ';').join('\n');
          expect('几千行', edit(source, () => { caret('let a = 1;'); paste('\n' + lines); }), source.replace('1;', () => '1;\n' + lines));
          expect('仍是一个代码块', String(root.querySelectorAll('pre').length), '1');
          expect('替换整块内容', edit(source, () => {
            const n = textNode('let a');
            getSelection().setBaseAndExtent(n, 0, n, n.data.length - 1);
            paste('  一\n\n二');
          }), source.replace(/let a[^]*c = 3;/, '  一\n\n二'));
          expect('光标在收尾换行之后', edit(source, () => {
            const n = textNode('c = 3');
            getSelection().collapse(n, n.data.length);
            paste('\n一\n二');
          }), source.replace('c = 3;', 'c = 3;\n一\n二'));
          // 很长的文字会被 HTML 解析拆成几段，开头和拆分处的空白都不能丢
          for (const lead of ['  ', '\t', '\n\n  ']) for (const at of [65535, 65536, 65537, 131072]) {
            const long = lead + 'a'.repeat(at - lead.length) + ' \t\n\n  b <c>\n\t末行';
            for (const [text, needle] of [[source, 'let a = 1;'], ['```js\nx\n```\n', 'x']]) {
              const wanted = text.replace(needle, () => needle + long);
              expect('长文字 ' + JSON.stringify(lead) + at, String(edit(text, () => { caret(needle); paste(long); }) === wanted), 'true');
              MarkPeak.undo();
              expect('长文字一步撤销', String(written() === text), 'true');
            }
          }
          edit(source, () => { caret('let a = 1;'); paste('\n' + lines); });
          const caretBox = getSelection().getRangeAt(0).cloneRange();
          caretBox.setStart(caretBox.startContainer, caretBox.startOffset - 1);
          const { top, bottom } = caretBox.getBoundingClientRect();
          expect('粘贴后能看到光标', String(top >= 0 && bottom <= innerHeight), 'true');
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
