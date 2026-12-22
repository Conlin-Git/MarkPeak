import WebKit
import XCTest

/// 只在预览中排版的语法：高亮、提示块、目录、脚注、文首信息。编辑时必须原样保留。
@MainActor
final class ExtendedSyntaxTests: WebScriptTestCase {
    private static let sample = """
        ---
        title: "示例"
        tags: [笔记, 测试]
        authors:
          - 甲
          - 乙
        ---

        [TOC]

        # 开头

        正文 ==高亮== 与脚注[^a]，再引用一次[^a]，还有[^missing]。

        ## 小节

        > [!WARNING] 小心**这里**
        > 第一行
        >
        > 第二段

        > [!tip]
        > 建议

        [^a]: 脚注说明 *斜体*

            第二段说明
        [^b]: 没有被引用

        # 结尾

        a == b，c==d
        """

    func testPreviewDecorations() async throws {
        try await check(#"""
          MarkPeak.render(source, '', false, 1);
          const text = (q) => [...root.querySelectorAll(q)].map(n => n.textContent.trim().replace(/\s+/g, ' '));
          expect('高亮', JSON.stringify(text('mark')), '["高亮"]');
          expect('目录', JSON.stringify(text('.mp-toc a')), '["开头","小节","结尾"]');
          expect('目录层级', String(root.querySelectorAll('.mp-toc ul ul a').length), '1');
          expect('提示块', JSON.stringify(text('.mp-callout-title')), '["小心这里","提示"]');
          expect('提示块正文', JSON.stringify(text('.mp-callout-warning > p:not(.mp-callout-title)')), '["第一行","第二段"]');
          expect('脚注编号', JSON.stringify(text('.mp-note-ref')), '["1","1"]');
          expect('脚注列表', String(root.querySelectorAll('.mp-footnotes > ol > li').length), '2');
          expect('脚注内容', text('.mp-footnotes li')[0], '脚注说明 斜体 第二段说明 ↩');
          expect('脚注在文末', root.lastElementChild.className, 'mp-footnotes');
          expect('没有定义的脚注', String(root.textContent.includes('[^missing]')), 'true');
          expect('文首信息', JSON.stringify(text('.mp-front-key').map((k, i) => k + '=' + text('.mp-front-value')[i])), '["title=示例","tags=笔记、测试","authors=甲、乙"]');
          expect('跳转目标', String([...root.querySelectorAll('a[href^="#"]')].every(a => document.getElementById(decodeURIComponent(a.getAttribute('href').slice(1))))), 'true');
          """#, arguments: ["source": Self.sample])
    }

    func testEditingKeepsSourceAndSwitchingBack() async throws {
        try await check(#"""
          MarkPeak.render(source, '', false, ++revision);
          MarkPeak.setMode(true);
          expect('编辑时显示源码', String(!!root.querySelector('mark, .mp-callout, .mp-toc, .mp-footnotes, .mp-front')), 'false');
          expect('切换不改源码', MarkPeak.editSnapshot(revision).markdown, source);
          touch('与脚注')();
          expect('只改一处', written(), source.replace('与脚注', '与脚注改'));
          MarkPeak.setMode(false);
          expect('回到预览', String(root.querySelectorAll('mark, .mp-callout, .mp-toc, .mp-footnotes, .mp-front').length), '6');
          for (const needle of ['高亮', '第一行', '脚注说明', '没有被引用']) keeps(needle, source, needle);
          """#, arguments: ["source": Self.sample])
    }

    func testPlainTextIsNotMistaken() async throws {
        try await check(#"""
          for (const [name, text] of [['比较', 'if a == b && c == d'], ['三个等号', 'a === b === c'], ['分隔线', '=====\n\n====='], ['代码', '`==x==`']]) {
            MarkPeak.render(text, '', false, ++revision);
            expect(name, String(!!root.querySelector('mark')), 'false');
          }
          MarkPeak.render('> 引用 [!NOTE]\n\n正文 [TOC] 说明\n\n---\n\n不是文首', '', false, ++revision);
          expect('不误判', String(!!root.querySelector('.mp-callout, .mp-toc, .mp-front')), 'false');
          MarkPeak.render('---\nnested:\n  a: 1\n---\n\n正文', '', false, ++revision);
          expect('复杂写法按原文', root.querySelector('.mp-front-raw').textContent, 'nested:\n  a: 1');
          """#)
    }

    func testCopyAndExportCarryDecorations() async throws {
        try await check(#"""
          for (const editable of [false, true]) {
            MarkPeak.render(source, '', editable, ++revision);
            getSelection().removeAllRanges();
            const page = (await MarkPeak.exportPage()).body;
            for (const part of ['<mark>', 'mp-callout-warning', 'mp-footnotes', 'mp-toc']) expect('导出 ' + part, String(page.includes(part)), 'true');
            expect('不导出文首信息', String(/mp-front|笔记、测试/.test(page)), 'false');
            const plain = await MarkPeak.copyRich('plain');
            const green = await MarkPeak.copyRich('green');
            expect('复制没有类名', String(/class=|id=/.test(green.html)), 'false');
            expect('复制有提示块样式', String(green.html.includes('#FDF5E7')), 'true');
            expect('主题不同', String(plain.html !== green.html && green.html.includes('#1E7F4F')), 'true');
            expect('没有失效的跳转', String(/href="#|↩/.test(green.html)), 'false');
            expect('纯文本', String(plain.text.includes('小心这里')), 'true');
          }
          """#, arguments: ["source": Self.sample])
    }

    func testCopiedDiagramKeepsColorsWithoutStylesheet() async throws {
        try await check(#"""
          for (const editable of [false, true]) {
            MarkPeak.render('```mermaid\ngraph LR\nA[甲]-->B[乙]\n```', '', editable, ++revision);
            const { html } = await MarkPeak.copyRich('blue');
            const box = document.createElement('div');
            box.innerHTML = html;
            const shape = box.querySelector('svg .node rect, svg rect[style*="fill"]');
            expect('图形带颜色', String(/fill:\s*rgb\(2\d\d, 2\d\d, 2\d\d\)/.test(shape?.getAttribute('style'))), 'true');
            expect('不依赖样式表', String(!!box.querySelector('style, [class]')), 'false');
            expect('没有留下临时节点', String(document.querySelectorAll('body > div[style*="-99999px"]').length), '0');
          }
          """#)
    }

    func testReadingPositionFollowsChanges() async throws {
        try await check(#"""
          const lines = Array.from({ length: 200 }, (_, i) => '段落 ' + i);
          const text = lines.join('\n\n');
          MarkPeak.openAt(120);
          MarkPeak.render(text, '', false, 1);
          const at = () => document.elementFromPoint(300, 40)?.textContent;
          expect('恢复位置', at(), '段落 60');
          MarkPeak.render('新增一\n\n新增二\n\n' + text + '\n\n结尾', '', false, 2);
          expect('前面增加内容后不跳动', at(), '段落 60');
          MarkPeak.render(text, '', false, 3);
          expect('前面删除内容后不跳动', at(), '段落 60');
          """#)
    }

    func testFocusAndTypewriterLeaveSourceAlone() async throws {
        try await check(#"""
          const text = Array.from({ length: 60 }, (_, i) => '段落 ' + i).join('\n\n');
          MarkPeak.render(text, '', true, ++revision);
          MarkPeak.setWriting({ focus: true, typewriter: true });
          caret('段落 40');
          await new Promise(done => setTimeout(done, 60));
          expect('当前段落', root.querySelector('[data-mp-now]')?.textContent, '段落 40');
          document.dispatchEvent(new KeyboardEvent('keydown', { key: 'x' }));
          type('改');
          const box = root.querySelector('[data-mp-now]').getBoundingClientRect();
          expect('光标行居中', String(Math.abs(box.top + box.height / 2 - innerHeight / 2) < 30), 'true');
          expect('写回', written(), text.replace('段落 40', '段落 40改'));
          expect('复制不带标记', String((await MarkPeak.copyRich('plain')).html.includes('data-mp')), 'false');
          MarkPeak.setWriting({ focus: false, typewriter: false });
          expect('关闭后还原', String(!!root.querySelector('[data-mp-now]')), 'false');
          """#)
    }
}
