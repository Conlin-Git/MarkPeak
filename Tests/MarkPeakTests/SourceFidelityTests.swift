import AppKit
import WebKit
import XCTest
@testable import MarkPeak

/// 可视区编辑写回源码：没有改动的内容必须逐字节保留。
@MainActor
final class SourceFidelityTests: WebScriptTestCase {
    func testEveryTextNodeEditKeepsOtherLinesByteForByte() async throws {
        for (name, source) in [("README", Self.readme), ("博客", Self.blog)] {
            for text in [source, source.replacingOccurrences(of: "\n", with: "\r\n")] {
                try await check(#"""
                  const before = source.split('\n');
                  const count = () => {
                    const nodes = [];
                    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
                    for (let n = walker.nextNode(); n; n = walker.nextNode())
                      if (n.data.trim() && !n.parentElement.closest('[contenteditable="false"], button')) nodes.push(n);
                    return nodes;
                  };
                  let total = 1;
                  for (let i = 0; i < total; i++) {
                    const after = edit(source, () => {
                      const nodes = count();
                      total = nodes.length;
                      const n = nodes[i];
                      n.insertData(n.data.length - n.data.trimStart().length + Math.ceil(n.data.trim().length / 2), '改');
                    }).split('\n');
                    const changed = after.filter((line, k) => line !== before[k]);
                    if (after.length !== before.length || changed.length !== 1 || !changed[0].includes('改'))
                      throw new Error(name + ' 第 ' + i + ' 处编辑影响了其他行：' + JSON.stringify(changed.slice(0, 4)));
                  }
                  if (total < 30) throw new Error(name + ' 只检查了 ' + total + ' 处');
                  """#, arguments: ["source": text, "name": name])
            }
        }
    }

    func testReferenceDefinitionsSurviveEditsAndDeletions() async throws {
        try await check(#"""
          keeps('文末定义', '正文 [a]\n\n末段\n\n[a]: https://x.com\n', '末段');
          keeps('徽章', '# 项目\n\n[![CI][badge]][ci]\n\n正文\n\n[badge]: https://img.shields.io/x.svg\n[ci]: https://ci.example.com\n', '正文');
          keeps('段间定义', '一\n\n[a]: https://x.com\n\n二 [a]\n\n三\n', '一');
          keeps('只有一段', '---\nt: 1\n---\n\n正文\n\n[a]: https://x.com', '正文');
          expect('删除定义前的段落', edit('一 [a]\n\n二\n\n[a]: https://x.com\n\n三\n', () => root.children[1].remove()),
            '一 [a]\n\n[a]: https://x.com\n\n三\n');
          expect('删除末段', edit('一 [a]\n\n二\n\n[a]: https://x.com\n', () => root.children[1].remove()), '一 [a]\n\n[a]: https://x.com\n');
          """#)
    }

    func testUnclosedTagsNeverSwallowOtherBlocks() async throws {
        try await check(#"""
          for (const tag of ['div', 'p', 'section', 'details', 'table', 'ul', 'li', 'pre', 'h1', 'form', 'center', 'title', 'script', 'style',
            'template', 'button', 'select', 'textarea', 'plaintext', 'Integer', 'b', 'a href="x"'])
            keeps('<' + tag + '>', '第一段\n\n使用 <' + tag + '> 标签\n\n第二段\n\n## 小节\n\n第三段\n', '第一段');
          keeps('居中块', '<div align="center">\n\n# 标题\n\n</div>\n\n正文\n\n结尾\n', '正文');
          keeps('居中块内', '<div align="center">\n\n# 标题\n\n</div>\n\n正文\n', '标题');
          keeps('表格布局', '<table>\n<tr>\n<td>\n\n![图](a.png)\n\n</td>\n</tr>\n</table>\n\n正文\n', '正文');
          // 预览里未闭合的标签也只影响自己这一段
          MarkPeak.render('使用 <title> 标签\n\n第二段', '', false, ++revision);
          if (!root.innerText.includes('第二段')) throw new Error('预览丢失后文');
          """#)
    }

    func testHardBreaksRoundTrip() async throws {
        try await check(#"""
          keeps('两个空格', '地址：  \n北京市  \n海淀区\n', '海淀区');
          keeps('反斜杠', '地址：\\\n北京市\n', '北京市');
          keeps('引用', '> 一  \n> 二\n', '二');
          keeps('列表', '- 一  \n  二\n- 三\n', '三');
          keeps('br 标签', '甲<br>乙<br/>丙\n', '丙');
          let text = edit('甲乙\n', () => { caret('甲'); document.execCommand('insertLineBreak'); });
          expect('插入换行', text, '甲\\\n乙\n');
          text = edit(text, () => { caret('乙'); type('丙'); });
          expect('重新渲染后再编辑', text, '甲\\\n乙丙\n');
          expect('换行后加粗', edit('甲  \n乙丙\n', () => {
            const n = textNode('乙丙');
            getSelection().setBaseAndExtent(n, n.data.indexOf('乙'), n, n.data.indexOf('丙'));
            MarkPeak.format('bold');
          }), '甲  \n**乙**丙\n');
          const lineBreak = (needle) => () => { caret(needle); document.execCommand('insertLineBreak'); };
          expect('段尾换行不留反斜杠', edit('甲 <!-- c -->\n\n乙\n', lineBreak('乙')), '甲 <!-- c -->\n\n乙\n');
          expect('网址后换行', edit('见 https://x.com/a 结尾\n', lineBreak('https://x.com/a')), '见 https://x.com/a  \n结尾\n');
          """#)
    }

    func testInlineHTMLAndCommentsSurvive() async throws {
        try await check(#"""
          keeps('行内注释', '你好 <!-- TODO --> 结尾\n', '你好');
          keeps('锚点', '## <a name="intro"></a>标题\n', '标题');
          keeps('链接属性', '去 <a href="https://x.com" target="_blank">那里</a> 看\n', '去');
          keeps('泛型', '使用 List<Integer> 即可\n', '使用');
          keeps('列表里的 HTML', '- 一\n- 二\n\n  <details><summary>更多</summary>隐藏</details>\n\n- 三\n', '一');
          keeps('引用里的 HTML', '> 文字\n>\n> <div align="center">图</div>\n', '文字');
          expect('拆分段落', edit('甲乙 <!-- c --> 丙\n', () => { caret('甲'); document.execCommand('insertParagraph'); }), '甲\n\n乙 <!-- c --> 丙\n');
          expect('取消 b 标签', edit('前 <b>粗</b> 后\n', () => {
            getSelection().setBaseAndExtent(textNode('粗'), 0, textNode('粗'), 1);
            MarkPeak.format('bold');
          }), '前 粗 后\n');
          expect('改链接地址', edit('前 <a href="b.md" target="_blank">链接</a> 后\n', () => {
            caret('链');
            MarkPeak.linkInfo();
            MarkPeak.applyLink('c.md');
          }), '前 <a href="c.md" target="_blank">链接</a> 后\n');
          """#)
    }

    func testTogglingTaskChangesOnlyItsBrackets() async throws {
        try await check(#"""
          const source = '* [ ] 甲 <!-- id:1 -->\n* [x] 乙\n    * 子项\n\n> 1. [ ] 丙\n\n[a]: https://x.com\n';
          expect('勾选', edit(source, () => root.querySelectorAll('input')[0].click()), source.replace('[ ] 甲', '[x] 甲'));
          expect('取消', edit(source, () => root.querySelectorAll('input')[1].click()), source.replace('[x] 乙', '[ ] 乙'));
          expect('引用内', edit(source, () => root.querySelectorAll('input')[2].click()), source.replace('[ ] 丙', '[x] 丙'));
          expect('空任务', edit('- [ ] 甲\n- [ ]\n', touch('甲')), '- [ ] 甲改\n- [ ]\n');
          expect('勾选后继续输入', edit(source, () => { root.querySelectorAll('input')[0].click(); written(); touch('乙')(); }),
            source.replace('[ ] 甲', '[x] 甲').replace('乙', '乙改'));
          """#)
    }

    func testStructuralEditsKeepListStyle() async throws {
        try await check(#"""
          const enter = (needle) => () => { caret(needle); document.execCommand('insertParagraph'); type('新'); };
          expect('星号列表', edit('* 一\n* 二\n    * 三\n    * 四\n\n尾\n', enter('三')), '* 一\n* 二\n    * 三\n    * 新\n    * 四\n\n尾\n');
          expect('全部写 1.', edit('1. 一\n1. 二\n', enter('一')), '1. 一\n1. 新\n1. 二\n');
          expect('递增编号', edit('1. 一\n2. 二\n', enter('一')), '1. 一\n2. 新\n3. 二\n');
          expect('紧挨的标题改正文', edit('# 标题\n正文\n', () => { caret('标题'); MarkPeak.format('p'); }), '标题\n\n正文\n');
          """#)
    }

    func testUnsafeResultIsRejectedAndDraftKept() async throws {
        try await check(#"""
          const source = '甲\n\n乙\n\n丙\n';
          const posts = [];
          MarkPeak.render(source, '', true, ++revision);
          // 模拟写回时漏掉了没有编辑过的第三段
          const hidden = root.children[2];
          const nodes = Object.getOwnPropertyDescriptor(Node.prototype, 'childNodes').get;
          Object.defineProperty(root, 'childNodes', { configurable: true, get() { return [...nodes.call(root)].filter((n) => n !== hidden); } });
          caret('甲');
          type('新');
          const after = written();
          delete root.childNodes;
          expect('不写回', after, source);
          if (root.getAttribute('contenteditable') !== 'false') throw new Error('应停止编辑');
          if (!root.textContent.includes('甲新')) throw new Error('页面应保留刚才的输入');
          MarkPeak.discardEdit();
          if (root.getAttribute('contenteditable') !== 'true' || root.textContent.includes('新')) throw new Error('应还原');
          caret('乙');
          type('改');
          expect('还原后可继续编辑', written(), source.replace('乙', '乙改'));
          // 自检不通过时直接切到预览：回到上一次的内容，导出不受影响
          Object.defineProperty(root, 'childNodes', { configurable: true, get() { return [...nodes.call(root)].filter((n) => !n.textContent.includes('丙')); } });
          caret('甲');
          type('丁');
          MarkPeak.setMode(false);
          delete root.childNodes;
          const page = await MarkPeak.exportPage();
          expect('预览', page.body.replace(/<[^>]+>|\s/g, ''), '甲乙改丙');
          """#)
    }

    func testFirstSaveKeepsCaretUndoAndPendingInput() async throws {
        _ = NSApplication.shared
        let session = DocumentSession(templateURL: Self.template)
        session.webView.frame = CGRect(x: 0, y: 0, width: 850, height: 640)
        session.mode = .edit
        session.attach(fileURL: nil, markdown: "第一段\n\n第二段 ![图](a.png)\n")
        var text = ""
        session.onEdit = { text = $0 }
        func wait(_ label: String, _ ready: () async throws -> Bool) async throws {
            for _ in 0..<150 {
                if (try? await ready()) == true { return }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTFail(label)
        }
        try await wait("加载") {
            try await session.webView.evaluateJavaScript("document.querySelectorAll('#content[contenteditable] > p').length > 1") as? Bool == true
        }
        _ = try await session.webView.evaluateJavaScript("""
            document.getElementById('content').focus();
            getSelection().collapse(document.querySelectorAll('#content > p')[1].firstChild, 3);
            document.execCommand('insertText', false, '甲'); 1
            """)
        try await wait("第一次写回") { text.contains("甲") }
        // 写回前的最后一笔输入之后，文稿立刻有了路径
        _ = try await session.webView.evaluateJavaScript("document.execCommand('insertText', false, '乙'); 1")
        session.fileURL = URL(fileURLWithPath: "/tmp/MarkPeak 测试/新文稿.md")
        try await wait("保存前的输入不丢失") { text == "第一段\n\n第二段甲乙 ![图](a.png)\n" }
        let image = try await session.webView.evaluateJavaScript("document.querySelector('#content img').src") as? String
        XCTAssertEqual(image, URL(fileURLWithPath: "/tmp/MarkPeak 测试/a.png").absoluteString)
        _ = try await session.webView.evaluateJavaScript("document.execCommand('insertText', false, '丙'); 1")
        try await wait("光标留在原处") { text == "第一段\n\n第二段甲乙丙 ![图](a.png)\n" }
        for _ in 0..<3 { _ = try await session.webView.evaluateJavaScript("MarkPeak.undo(); 1") }
        try await wait("撤销记录保留") { text == "第一段\n\n第二段 ![图](a.png)\n" }
    }

    private static let readme = #"""
    <div align="center">

    # 项目 & 名称

    [![CI][badge]][ci] [![npm](https://img.shields.io/npm/v/x.svg)](https://www.npmjs.com/package/x) <img src="docs/logo.png" width="120">

    </div>

    ---

    一句话介绍，支持 `List<T>` 与 List<Integer>，见 [文档](./docs/中文%20说明.md) 和 [指南](docs/指南.md "标题")。<!-- TODO: 补充 -->
    第二行软换行 __粗体__ 与 _斜体_、~~删除~~，以及 snake_case 和 `a|b`。

    ## 目录
    - [安装](#安装--配置)
    - [用法](#用法)
        - [命令行](#命令行)
        - [API][api]
    * 另一种列表
    * 第二项
      带续行

    ## <a name="install"></a>安装 & 配置

    1. 下载 <kbd>⌘</kbd>+<kbd>S</kbd>
    1. 解压

       ```SH title="install.sh" {1,3}
       npm install   --save x
       # 注释

       echo "done"
       ```
    1. 运行
       > 提示：路径 `C:\dir` 或 ~/path
       > 第二行

    | 参数 | 说明 | 默认 |
    |:-----|:---:|---:|
    | `--out` | 输出 目录 | `dist` |
    |`--mode`|模式 a\|b|<br>空|
    | 链接 | [api] 与 [x][ci] | 见 [^1] |

    > [!NOTE]
    > 这是提示，脚注见 [^note]。
    >
    > - 引用里的列表
    >   1. 嵌套

    地址：  
    北京市  
    海淀区

    <details>
    <summary>展开</summary>

    隐藏 **内容**

    </details>

    ~~~python
    def f(x): return x**2  # `code`
    ~~~

    - [ ] 任务一 <!-- id:1 -->
    - [x] 任务二
        - [ ] 子任务

    * * *

    行内公式 $\alpha_{1} + \mathbf{x}_{i} + \mathbf{y}_{j}$ 与 $a*b*c$ 结束，价格 \$5。

    $$
    \begin{pmatrix} a & b \\ c & d \end{pmatrix}
    $$

    [^1]: 第一条脚注说明 文字
    [^note]: http://example.com/note

    联系 <foo@bar.com> 或 https://example.com/中文/页 结尾\*星号\*  

    [badge]: https://img.shields.io/badge/x.svg
    [ci]: https://ci.example.com "CI"


    [api]: ./api.md

    """#

    private static let blog = #"""
    ---
    title: "标题: 带冒号"
    tags: [a, b]
    date: 2026-12-01
    ---


    标题一
    ======

    　　全角缩进的段落，含 &nbsp;实体&copy; 与 &emsp;空白。
    　　第二行也缩进。


    副标题
    ---

    *	制表符缩进
    	*	嵌套制表符
    	*	第二个

    + 加号列表

      第二段

    + 第二项


        缩进代码 a
            缩进代码 b

    10) 从十开始
    11) 十一
        内容续行

    A line with trailing backslash\
    next line <span style="color:red">红色 *强调*</span> end.

    Term<br>下一行<br/>再下一行

    | a | b
    |---|---
    | 1 | 2
    | 3 | `x`

    > 引用一
    继续的懒行

    > 引用二
    > > 嵌套引用
    >
    > ```js
    > const a = '`';
    > ```

    ***粗斜体*** 与 **粗 _斜_ 粗**，[链接 `代码`](<a b.md> '单引号标题') ![图 *a*](img%20a.png)

    <!-- 独立注释 -->
    最后一段，没有换行符
    """#
}
