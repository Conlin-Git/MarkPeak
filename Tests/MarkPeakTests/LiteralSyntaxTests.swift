import XCTest
@testable import MarkPeak

/// 公式、脚注、提示块等由其他工具解析的语法：编辑不改写，预览按原文排版。
@MainActor
final class LiteralSyntaxTests: WebScriptTestCase {
    func testEditingKeepsMathFootnotesAndCallouts() async throws {
        try await check(#"""
          keeps('脚注', '文字[^1] 结尾\n\n[^1]: 这是 说明\n[^2]: http://x.com\n', '文字');
          keeps('提示块', '> [!NOTE]\n> 你好 世界\n', '你好');
          keeps('目录与 Wiki 链接', '[TOC] 看 [[Page Name]] 吧\n', '看');
          keeps('行内公式', '设 $\\alpha_{1} + \\mathbf{x}_{i} + \\mathbf{y}_{j}$ 成立\n', '设');
          keeps('块公式', '式：\n$$\n\\begin{pmatrix} a \\\\ b \\end{pmatrix}\n$$\n完\n', '式');
          keeps('转义', '花费 \\$HOME/\\$PATH 与 \\[^1] &nbsp;完\n', '花费');
          keeps('普通符号', '路径 ~/a 与 C:\\dir，a < b\n', '路径');
          const split = (needle) => () => { caret(needle); document.execCommand('insertParagraph'); };
          expect('拆分段落', edit('开头 $\\alpha_{1}$ 与 [^1]、[[Page]] &nbsp;x \\$5$ 尾\n', split('开头')),
            '开头\n\n$\\alpha_{1}$ 与 [^1]、[[Page]] &nbsp;x \\$5$ 尾\n');
          expect('改脚注编号', edit('见 [^1][^2] 好\n', () => { textNode('[^1]').data = '[^3]'; }), '见 [^3][^2] 好\n');
          expect('改块公式', edit('$$\na\n- b\n= c\n$$\n', () => { const n = textNode('- b'); n.data = n.data.replace('- b', '- b+d'); }), '$$\na\n- b+d\n= c\n$$\n');
          expect('键入', edit('', () => { root.focus(); type('式 $\\frac{a}{b}$ 见 [^1]，C:\\dir a < b ~/x *y'); }), '式 $\\frac{a}{b}$ 见 [^1]，C:\\dir a < b ~/x \\*y\n');
          keeps('改行内公式', '设 $a*b*c$ 成立\n', '$a');
          expect('公式后输入数字', edit('设 $a*b*c$ 成立\n', () => { caret('$a*b*c$'); type('1'); }), '设 $a\\*b\\*c$1 成立\n');
          keeps('链接里的脚注', '看 [链接 [^1] 说明](a.md) 完\n', '看');
          """#)
    }

    func testPreviewRendersFormulasFromOriginalSource() async throws {
        try await check(#"""
          const formulas = async (source) => {
            MarkPeak.render(source, '', false, ++revision);
            const channel = new MessageChannel();
            const until = performance.now() + 3000;
            while (root.querySelector('.mp-math:not(:has(.katex))') && performance.now() < until)
              await new Promise((resolve) => { channel.port1.onmessage = resolve; channel.port2.postMessage(0); });
            return JSON.stringify([...root.querySelectorAll('annotation')].map((a) => a.textContent.trim()));
          };
          const shows = async (name, source, wanted) => expect(name, await formulas(source), JSON.stringify(wanted));
          await shows('矩阵换行', '$$\n\\begin{pmatrix} a \\\\ b \\end{pmatrix}\n$$', ['\\begin{pmatrix} a \\\\ b \\end{pmatrix}']);
          await shows('花括号', '集合 $\\{x \\, | x>0\\}$', ['\\{x \\, | x>0\\}']);
          await shows('下划线与星号', '$\\mathbf{x}_{i} + \\mathbf{y}_{j}$ 和 $a*b*c$', ['\\mathbf{x}_{i} + \\mathbf{y}_{j}', 'a*b*c']);
          await shows('行首减号和等号', '$$\na\n- b\n= c\n$$', ['a\n- b\n= c']);
          await shows('HTML 表格内', '<table><tr><td>$x_1$</td></tr></table>', ['x_1']);
          await shows('变量与价格不是公式', '用 $HOME/$USER，\\$HOME/\\$PATH，$10 到 $20', []);
          if (!root.textContent.includes('$HOME/$USER，$HOME/$PATH，$10 到 $20')) throw new Error(root.textContent);
          """#)
    }

    func testCodeFenceInfoSurvives() async throws {
        try await check(#"""
          const source = '```JS title="app.js" {1,3}\nconst a = 1;\n```\n';
          keeps('改代码', source, 'const a');
          keeps('列表内', '* 甲\n\n  ```JS title="a"\n  x\n  ```\n\n* 乙\n', '乙');
          const language = (lang) => () => { root.querySelector('.code-lang').click(); MarkPeak.setCodeLang(lang); };
          expect('改语言', edit(source, language('ts')), source.replace('JS', 'ts'));
          expect('清空语言', edit(source, language('')), '```\nconst a = 1;\n```\n');
          keeps('波浪线围栏', '~~~js a`b\nx\n~~~\n', 'x');
          """#)
    }
}
