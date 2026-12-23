import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import MarkPeak

/// 点选图片后调整大小、角度和位置，以及简历形象照的取景。操作都通过页面上的鼠标、键盘和工具条进行
@MainActor
final class PictureTests: WebScriptTestCase {
    private static let tools = #"""
        const picture = (w, h) => { const c = document.createElement('canvas'); c.width = w; c.height = h; c.getContext('2d').fillRect(0, 0, w, h); return c.toDataURL(); };
        const A = picture(200, 100), B = picture(60, 60);
        // 隐藏窗口里的定时器会被节流到每秒一次，用消息通道等待
        const channel = new MessageChannel();
        const turnover = () => new Promise((done) => { channel.port1.onmessage = done; channel.port2.postMessage(0); });
        const loaded = async () => {
          const until = performance.now() + 3000;
          do await turnover(); while (performance.now() < until && Array.from(document.images).some((img) => !img.complete));
          await turnover();
        };
        const open = async (source) => { MarkPeak.render(source, 'file:///tmp/doc/', true, ++revision); await loaded(); };
        const at = (index = 0) => root.querySelectorAll('img')[index];
        const mouse = (type, target, x, y, extra) => target.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, button: 0, clientX: x, clientY: y, ...extra }));
        const middle = (el) => { const r = el.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; };
        const drag = (el, dx, dy, extra) => {
          const [x, y] = middle(el);
          mouse('mousedown', el, x, y, extra);
          mouse('mousemove', window, x + dx, y + dy, extra);
          mouse('mouseup', window, x + dx, y + dy, extra);
        };
        const pick = (index) => { const [x, y] = middle(at(index)); mouse('mousedown', at(index), x, y); mouse('mouseup', window, x, y); };
        const bar = (name) => document.querySelector(`.mp-pick-bar [data-act="${name}"]`);
        const press = (name) => bar(name).click();
        const fill = (name, value) => { bar(name).focus(); bar(name).value = value; bar(name).dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true })); };
        const key = (name, extra) => root.dispatchEvent(new KeyboardEvent('keydown', { key: name, bubbles: true, cancelable: true, ...extra }));
        const picking = () => !!document.querySelector('.mp-pick.show');
        const same = (name, text) => expect(name, written().replaceAll(A, 'a').replaceAll(B, 'b'), text);
        // 重新打开后的版面与正在编辑的一致
        const look = () => JSON.stringify([Array.from(root.querySelectorAll('img'), (img) => { const r = img.getBoundingClientRect(); return [r.left, r.width, r.height].map(Math.round); }), root.textContent.replace(/\s+/g, '')]);
        const reopens = async (name) => { const before = look(); await open(written()); expect(name + '：重开后一致', look(), before); };

        """#

    private func run(_ script: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await check(Self.tools + script, file: file, line: line)
    }

    func testSizeAngleAndPlaceAreWrittenAsPortableHTML() async throws {
        try await run(#"""
          await open(`前文\n\n![图](${A})\n\n后文\n`);
          pick();
          expect('选中', String(picking()), 'true');
          same('点选不改内容', '前文\n\n![图](a)\n\n后文\n');
          press('50%');
          same('宽度', '前文\n\n<img src="a" alt="图" width="50%">\n\n后文\n');
          await loaded();
          expect('调整后仍选中', String(picking()), 'true');
          press('center');
          same('居中', '前文\n\n<p align="center"><img src="a" alt="图" width="50%"></p>\n\n后文\n');
          await loaded();
          fill('width', '120');
          fill('angle', '15');
          same('宽度和角度', '前文\n\n<p align="center"><img src="a" alt="图" width="120" style="transform: rotate(15deg)"></p>\n\n后文\n');
          await loaded();
          await reopens('居中旋转');
          pick();
          press('wrap-right');
          same('右侧绕排', '前文\n\n<img src="a" alt="图" width="120" style="transform: rotate(15deg)" align="right">\n\n后文\n');
          await loaded();
          await reopens('绕排');
          pick();
          press('reset');
          same('还原成 Markdown', '前文\n\n![图](a)\n\n后文\n');
          MarkPeak.undo();
          same('一次撤销还原一步', '前文\n\n<img src="a" alt="图" width="120" style="transform: rotate(15deg)" align="right">\n\n后文\n');
          """#)
    }

    func testDragResizesAndRotates() async throws {
        try await run(#"""
          await open(`![图](${A})\n`);
          pick();
          const corner = (name) => document.querySelector(`.mp-pick-${name}`);
          drag(corner('se'), 60, 5);
          same('拖右下角', '<img src="a" alt="图" width="260">\n');
          await loaded();
          drag(corner('nw'), 100, 0);
          same('拖左上角', '<img src="a" alt="图" width="160">\n');
          await loaded();
          drag(corner('se'), 4000, 0);
          same('不超过正文宽度', '<img src="a" alt="图" width="100%">\n');
          await loaded();
          expect('与正文同宽', String(Math.round(at().getBoundingClientRect().width)), String(root.querySelector('p').clientWidth));
          drag(corner('se'), -9000, 0);
          same('不会缩没', '<img src="a" alt="图" width="24">\n');
          press('reset');
          await loaded();
          // 从正上方拖到右侧是 90°，松手前按 ⇧ 按 15° 对齐
          const knob = document.querySelector('.mp-pick-knob');
          const [cx, cy] = middle(at());
          const [kx, ky] = middle(knob);
          mouse('mousedown', knob, kx, ky);
          mouse('mousemove', window, cx + 80, cy + 1);
          mouse('mouseup', window, cx + 80, cy + 1);
          same('吸附到 90°', '<img src="a" alt="图" style="transform: rotate(90deg)">\n');
          await loaded();
          const box = at().getBoundingClientRect(), text = root.querySelector('p').getBoundingClientRect();
          expect('转动后的外框', `${Math.round(box.width)}x${Math.round(box.height)}`, '100x200');
          if (text.top > box.top + 1 || text.bottom < box.bottom - 1) throw new Error('占位没有跟着旋转');
          // Esc 取消，不写回
          const [x, y] = middle(corner('se'));
          mouse('mousedown', corner('se'), x, y);
          mouse('mousemove', window, x + 50, y);
          window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }));
          mouse('mouseup', window, x + 50, y);
          same('取消', '<img src="a" alt="图" style="transform: rotate(90deg)">\n');
          expect('画面恢复', String(Math.round(at().getBoundingClientRect().width)), '100');
          """#)
    }

    func testRotatedPictureNeverOverlapsText() async throws {
        try await run(#"""
          for (const [src, width] of [[A, ''], [A, ' width="300"'], [A, ' width="80%"'], [picture(80, 1600), ''], [picture(3000, 200), ''], [picture(3000, 200), ' width="50%"']]) {
            for (const turn of [15, 45, 90, -120, 180]) {
              await open(`上文\n\n<img src="${src}"${width} style="transform: rotate(${turn}deg)">\n\n下文\n`);
              if (!at().naturalWidth || !at().style.getPropertyValue('--turn-w')) throw new Error('图片没有载入');
              const box = at().getBoundingClientRect();
              const [above, , below] = Array.from(root.children, (el) => el.getBoundingClientRect());
              const name = `${width} ${turn}° ${JSON.stringify([above.bottom, box.top, box.bottom, below.top])}`;
              if (box.top < above.bottom - 1 || box.bottom > below.top + 1) throw new Error('压住文字 ' + name);
              if (box.left < above.left - 1 || box.right > above.right + 1) throw new Error('超出正文 ' + name + JSON.stringify([box.left, box.right, above.left, above.right]));
            }
          }
          """#)
    }

    func testPictureInsideTextIsSeparatedOnlyWhenAligned() async throws {
        try await run(#"""
          await open(`甲![图](${A})**乙**\n\n尾\n`);
          pick();
          press('25%');
          same('文字中间调整大小', '甲<img src="a" alt="图" width="25%">**乙**\n\n尾\n');
          await reopens('行内');
          pick();
          press('center');
          same('居中时单独成段', '甲\n\n<p align="center"><img src="a" alt="图" width="25%"></p>\n\n**乙**\n\n尾\n');
          await reopens('拆段');
          // 段首的标签后面紧跟换行会吞掉同一段的格式
          await open(`![图](${A})\n**乙**\n`);
          pick();
          press('50%');
          same('段首图片', '<img src="a" alt="图" width="50%"> **乙**\n');
          await reopens('段首');
          expect('格式还在', root.querySelector('strong')?.textContent, '乙');
          await open(`- ![图](${A})\n  **乙**\n- 丙\n`);
          pick();
          press('50%');
          same('列表', '- <img src="a" alt="图" width="50%"> **乙**\n- 丙\n');
          expect('列表里不能居中', String(bar('center').hasAttribute('data-off')), 'true');
          press('center');
          same('不改动', '- <img src="a" alt="图" width="50%"> **乙**\n- 丙\n');
          await reopens('列表');
          await open(`| 甲 | 乙 |\n| --- | --- |\n| ![图](${A}) | 丁 |\n`);
          pick();
          fill('width', '80px');
          same('表格', '| 甲 | 乙 |\n| --- | --- |\n| <img src="a" alt="图" width="80"> | 丁 |\n');
          await reopens('表格');
          await open(`> ![图](${A})\n>\n> 引用\n`);
          pick();
          press('right');
          same('引用', '> <p align="right"><img src="a" alt="图"></p>\n>\n> 引用\n');
          await reopens('引用');
          await open(`[![图](${A})](https://example.com "站点")\n`);
          pick();
          press('center');
          same('带链接的图片', '<p align="center"><a href="https://example.com" title="站点"><img src="a" alt="图"></a></p>\n');
          await loaded();
          press('left');
          same('带链接还原', '[![图](a)](https://example.com "站点")\n');
          """#)
    }

    func testExistingHTMLKeepsItsOwnWriting() async throws {
        try await run(#"""
          const source = `<p align='center'>\n  <img alt="a width=3" src='${A}' width=300 data-x="1"/>\n</p>\n\n正文\n`;
          await open(source);
          pick();
          expect('认出居中', String(bar('center').classList.contains('active')), 'true');
          fill('width', '180');
          same('只改宽度', `<p align='center'>\n  <img alt="a width=3" src='a' width="180" data-x="1"/>\n</p>\n\n正文\n`);
          fill('angle', '-30');
          same('只加角度', `<p align='center'>\n  <img alt="a width=3" src='a' width="180" data-x="1" style="transform: rotate(-30deg)"/>\n</p>\n\n正文\n`);
          await open(`<img src="${A}" style="zoom:50%; opacity: .5" />\n`);
          pick();
          press('25%');
          same('接管 Typora 的缩放', '<img src="a" style="opacity: .5" width="25%" />\n');
          // 一块 HTML 里有多张图
          await open(`<div>\n<img src="${A}"><img src="${B}">\n<b>说明</b>\n</div>\n\n尾\n`);
          pick(1);
          fill('width', '30');
          same('第二张', '<div>\n<img src="a"><img src="b" width="30">\n<b>说明</b>\n</div>\n\n尾\n');
          expect('多张时不能对齐', String(bar('left').hasAttribute('data-off')), 'true');
          key('Delete');
          same('只删这一张', '<div>\n<img src="a">\n<b>说明</b>\n</div>\n\n尾\n');
          pick();
          key('ArrowDown', { altKey: true });
          same('只移走这一张', '<div>\n<b>说明</b>\n</div>\n\n尾\n\n![](a)\n');
          """#)
    }

    func testDraggingMovesThePicture() async throws {
        try await run(#"""
          const drop = (index, target, below) => {
            const [x, y] = middle(at(index));
            const box = target.getBoundingClientRect();
            const to = below ? box.bottom - 2 : box.top + 2;
            mouse('mousedown', at(index), x, y);
            mouse('mousemove', window, x + 20, to);
            expect('显示落点', String(!!document.querySelector('.mp-drop')), 'false');
            mouse('mouseup', window, x + 20, to);
            expect('收起落点', String(!!document.querySelector('.mp-drop, .mp-drag')), 'false');
          };
          const text = '一 [甲][x]\n\n[x]: https://example.com\n\n二\n\n';
          await open(`${text}![图](${A})\n\n三\n`);
          drop(0, root.children[0], false);
          same('移到最前', `![图](a)\n\n${text}三\n`);
          await loaded();
          expect('移动后仍选中', String(picking()), 'true');
          key('ArrowDown', { altKey: true });
          same('⌥↓ 下移', `一 [甲][x]\n\n![图](a)\n\n[x]: https://example.com\n\n二\n\n三\n`);
          await loaded();
          drop(0, root.children[3], true);
          same('移到最后', '一 [甲][x]\n\n[x]: https://example.com\n\n二\n\n三\n\n![图](a)\n');
          MarkPeak.undo();
          same('撤销移动', `一 [甲][x]\n\n![图](a)\n\n[x]: https://example.com\n\n二\n\n三\n`);
          await open(`甲<img src="${A}" width="40">乙\n\n> ![引](${B})\n\n丙\n`);
          drop(0, root.children[2], true);
          same('从文字中取出', '甲乙\n\n> ![引](b)\n\n丙\n\n<img src="a" width="40">\n');
          await loaded();
          drop(0, root.children[0], false);
          same('空引用一并去掉', '![引](b)\n\n甲乙\n\n丙\n\n<img src="a" width="40">\n');
          await loaded();
          pick(0);
          key('ArrowUp', { altKey: true });
          same('已经在最前', '![引](b)\n\n甲乙\n\n丙\n\n<img src="a" width="40">\n');
          """#)
    }

    func testKeyboardAroundSelectedPicture() async throws {
        try await run(#"""
          await open(`前\n\n<img src="${A}" width="50">\n\n后\n`);
          pick();
          key('Enter');
          type('新段');
          same('回车另起一段', '前\n\n<img src="a" width="50">\n\n新段\n\n后\n');
          expect('取消选中', String(picking()), 'false');
          pick();
          key('Backspace');
          same('删除', '前\n\n新段\n\n后\n');
          MarkPeak.undo();
          await loaded();
          same('撤销删除', '前\n\n<img src="a" width="50">\n\n新段\n\n后\n');
          pick();
          key('x');
          type('x');
          same('打字不会替换图片', '前\n\n<img src="a" width="50">\n\nx\n\n新段\n\n后\n');
          pick();
          key('ArrowLeft');
          type('文');
          same('左移到前一段末尾', '前文\n\n<img src="a" width="50">\n\nx\n\n新段\n\n后\n');
          pick();
          mouse('mousedown', root.children[0], 5, 5);
          expect('点别处取消', String(picking()), 'false');
          MarkPeak.setMode(false);
          await loaded();
          pick();
          expect('预览时不能选', String(picking()), 'false');
          """#)
    }

    func testCopiedPictureKeepsItsSize() async throws {
        try await run(#"""
          const transfer = () => { const d = new DataTransfer(); return d; };
          for (const [name, source, wanted] of [
            ['块', `甲\n\n<p align="center"><img src="${A}" width="50"></p>\n\n乙\n`, '甲\n\n乙\n\n<p align="center"><img src="a" width="50"></p>\n'],
            ['行内', `甲<img src="${A}" width="50">丙\n\n乙\n`, '甲丙\n\n乙<img src="a" width="50">\n'],
          ]) {
            await open(source);
            pick();
            const data = transfer();
            root.dispatchEvent(new ClipboardEvent('cut', { bubbles: true, cancelable: true, clipboardData: data }));
            caret('乙');
            if (name === '块') { getSelection().modify('move', 'forward', 'documentboundary'); document.execCommand('insertParagraph'); }
            root.dispatchEvent(new ClipboardEvent('paste', { bubbles: true, cancelable: true, clipboardData: data }));
            same(name, wanted);
          }
          """#)
    }

    func testRichCopyCarriesSizeAndRotation() async throws {
        try await run(#"""
          MarkPeak.render(`<p align="center"><img src="a.png" width="100"></p>\n\n<img src="a.png" width="50%" style="transform: rotate(90deg)">\n\n<img src="b.png" width="80" align="right">\n`, 'file:///tmp/doc/', false, ++revision);
          const box = document.createElement('div');
          box.innerHTML = (await MarkPeak.copyRich('plain')).html;
          const [first, second, third] = box.querySelectorAll('img');
          expect('居中', first.closest('p').style.textAlign, 'center');
          expect('宽度', first.style.width, '100px');
          expect('旋转交给原生', second.getAttribute('src'), 'file:///tmp/doc/a.png#mp-turn=90');
          expect('不再重复旋转', second.style.transform, '');
          expect('绕排', third.style.float, 'right');
          """#)
    }

    // MARK: 形象照

    private static let resume = "---\nresume: %@\nphoto: %@\n---\n\n# 林小舟\n\n前端工程师 · 138 0000 0000 · a@b.co\n\n## 工作经历\n\n### 公司 | 2022.03 - 至今\n\n- 负责工作\n"

    func testPhotoStaysInItsFrameWithoutMovingText() async throws {
        try await run(#"""
          const photo = picture(300, 200);
          for (const style of ['classic', 'modern', 'serif']) {
            const source = (extra) => `---\nresume: ${style}\nphoto: ${photo}\n${extra}---\n\n# 林小舟\n\n前端工程师 · 138 0000 0000\n\n## 工作经历\n\n- 负责工作\n`;
            const texts = () => JSON.stringify(Array.from(root.querySelectorAll('h1, h2, p, li'), (el) => { const r = el.getBoundingClientRect(); return [r.left, r.top, r.width].map(Math.round); }));
            for (const edit of [false, true]) {
              const show = async (extra) => { MarkPeak.render(source(extra), 'file:///tmp/doc/', edit, ++revision); await loaded(); };
              await show('');
              await show(''); // 第一次渲染后可能出现滚动条，宽度稳定后再比较
              const plain = texts();
              for (const extra of ['photo-zoom: 2.5\n', 'photo-rotate: 33\n', 'photo-zoom: 1.4\nphoto-rotate: -90\nphoto-position: "0% 100%"\n', 'photo-shape: rounded\n']) {
                await show(extra);
                expect(`${style} ${edit} ${extra} 文字不动`, texts(), plain);
              }
              for (const shape of ['rect', 'square', 'circle']) for (const turn of [0, 20, 90, 200]) for (const place of ['0% 0%', '100% 100%']) {
                await show(`photo-shape: ${shape}\nphoto-rotate: ${turn}\nphoto-position: "${place}"\n`);
                const frame = document.querySelector('.mp-photo'), img = frame.querySelector('img');
                const box = frame.getBoundingClientRect(), mid = img.getBoundingClientRect();
                const scale = box.width / frame.offsetWidth, a = turn * Math.PI / 180;
                const [w, h] = [img.offsetWidth * scale / 2, img.offsetHeight * scale / 2];
                for (const [x, y] of [[box.left, box.top], [box.right, box.top], [box.left, box.bottom], [box.right, box.bottom]]) {
                  const [dx, dy] = [x - mid.left - mid.width / 2, y - mid.top - mid.height / 2];
                  const [px, py] = [Math.abs(dx * Math.cos(a) + dy * Math.sin(a)), Math.abs(dy * Math.cos(a) - dx * Math.sin(a))];
                  if (px > w + 1 || py > h + 1) throw new Error(`露角 ${shape} ${turn} ${place} ${[px, w, py, h]}`);
                }
                for (const el of root.querySelectorAll('h1, h1 + p')) {
                  const r = el.getBoundingClientRect();
                  if (r.right > box.left && r.left < box.right && r.bottom > box.top && r.top < box.bottom) throw new Error('文字压住照片');
                }
              }
            }
          }
          """#)
    }

    func testPhotoIsAdjustedOnThePage() async throws {
        try await run(#"""
          const photo = picture(300, 200);
          const head = (extra = '') => `---\nresume: classic\nphoto: a\n${extra}---\n\n# 甲\n\n正文\n`;
          const saved = (name, text) => expect(name, written().replace(photo, 'a'), text);
          await open(head().replace('photo: a', `photo: ${photo}`));
          const frame = () => document.querySelector('#cv-photo .mp-photo');
          drag(frame(), 8, 0);
          const x = /photo-position: (\d+)% 50%/.exec(written())?.[1];
          if (!(x < 50)) throw new Error('取景 ' + written());
          expect('仍选中', String(picking()), 'true');
          press('reset');
          saved('还原', head());
          fill('angle', '-12');
          saved('旋转', head('photo-rotate: -12\n'));
          bar('zoom').value = 180;
          bar('zoom').dispatchEvent(new Event('input', { bubbles: true }));
          saved('拖动滑块时不写回', head('photo-rotate: -12\n'));
          bar('zoom').dispatchEvent(new Event('change', { bubbles: true }));
          saved('松手写回', head('photo-rotate: -12\nphoto-zoom: 1.8\n'));
          const width = frame().offsetWidth;
          drag(document.querySelector('.mp-pick-sw'), -20, 20);
          const size = Number(/photo-width: (\d+)mm/.exec(written())?.[1]);
          if (!(size > 26 && size <= 40 && frame().offsetWidth > width)) throw new Error('大小 ' + written());
          key('Backspace');
          expect('退格不删照片', String(/photo: /.test(written())), 'true');
          for (let i = 0; i < 6; i++) MarkPeak.undo();
          saved('撤销', head());
          expect('照片不在可编辑内容里', String(!!root.querySelector('.mp-photo')), 'false');
          """#)
    }

    func testPhotoSettingsAreReadFromFrontMatter() async throws {
        try await run(#"""
          const read = (lines) => { MarkPeak.render(`---\nresume: modern\nphoto: a.jpg\n${lines}\n---\n\n# 甲\n`, 'file:///tmp/doc/', false, ++revision); return root; };
          expect('左侧', String(read('photo-side: left').hasAttribute('data-cv-left')), 'true');
          expect('默认右侧', String(read('').hasAttribute('data-cv-left')), 'false');
          expect('形状', read('photo-shape: circle').style.getPropertyValue('--cv-photo-radius'), '50%');
          expect('不认识的形状', read('photo-shape: constructor').style.getPropertyValue('--cv-photo-radius'), '0');
          read('photo-zoom: abc\nphoto-rotate: x\nphoto-position: foo');
          MarkPeak.render('# 甲\n', '', false, ++revision);
          expect('普通文稿没有残留', String(!!document.querySelector('.mp-photo, #cv-photo') || root.hasAttribute('data-cv-left')), 'false');
          """#)
    }

    // MARK: 原生裁切

    /// 四个象限不同颜色的图
    private func quadrants(_ url: URL, width: Int = 400, height: Int = 200) throws {
        let context = try ExportPage.bitmap(width: width, height: height)
        let colors: [(NSColor, Int, Int)] = [(.red, 0, 1), (.green, 1, 1), (.blue, 0, 0), (.yellow, 1, 0)]
        for (color, x, y) in colors {
            context.setFillColor(color.usingColorSpace(.sRGB)!.cgColor)
            context.fill(CGRect(x: x * width / 2, y: y * height / 2, width: width / 2, height: height / 2))
        }
        try ExportPage.png(XCTUnwrap(context.makeImage())).write(to: url)
    }

    private func name(_ image: NSBitmapImageRep, _ x: Double, _ y: Double) -> String {
        guard let color = image.colorAt(x: Int(x * Double(image.pixelsWide)), y: Int(y * Double(image.pixelsHigh)))?.usingColorSpace(.sRGB) else { return "?" }
        if color.alphaComponent < 0.5 { return "空" }
        let (r, g, b) = (color.redComponent > 0.5, color.greenComponent > 0.5, color.blueComponent > 0.5)
        return r && g && b ? "白" : r && g ? "黄" : r ? "红" : g ? "绿" : b ? "蓝" : "黑"
    }

    func testNativeCropMatchesPageGeometry() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("crop-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try quadrants(url)
        let corners = { (image: NSBitmapImageRep) in [(0.1, 0.1), (0.9, 0.1), (0.1, 0.9), (0.9, 0.9)].map { self.name(image, $0.0, $0.1) }.joined() }
        // 顺时针 90°：原来的左上角转到右上角
        let turned = try XCTUnwrap(PictureCrop.render(url, turn: 90))
        let right = try XCTUnwrap(NSBitmapImageRep(data: turned.data))
        XCTAssertEqual([right.pixelsWide, right.pixelsHigh], [200, 400])
        XCTAssertEqual(corners(right), "蓝红黄绿")
        let slanted = try XCTUnwrap(PictureCrop.render(url, turn: 45))
        XCTAssertEqual(slanted.ext, "png")
        XCTAssertEqual(name(try XCTUnwrap(NSBitmapImageRep(data: slanted.data)), 0.02, 0.02), "空")

        let shot = { (photo: PictureCrop.Photo) in try XCTUnwrap(PictureCrop.render(url, photo: photo).flatMap { NSBitmapImageRep(data: $0.data) }) }
        let center = try shot(PictureCrop.Photo())
        XCTAssertEqual(Double(center.pixelsHigh) / Double(center.pixelsWide), 1.4, accuracy: 0.01)
        XCTAssertEqual(corners(center), "红绿蓝黄")
        XCTAssertEqual(corners(try shot(PictureCrop.Photo(x: 0))), "红红蓝蓝")
        XCTAssertEqual(corners(try shot(PictureCrop.Photo(x: 100))), "绿绿黄黄")
        XCTAssertEqual(corners(try shot(PictureCrop.Photo(zoom: 4, x: 100, y: 100))), "黄黄黄黄")
        XCTAssertEqual(corners(try shot(PictureCrop.Photo(turn: 90, shape: .square))), "蓝红黄绿")
        let circle = try shot(PictureCrop.Photo(shape: .circle))
        XCTAssertEqual(name(circle, 0.02, 0.02), "空")
        XCTAssertEqual(circle.pixelsWide, circle.pixelsHigh)
        // 任何角度都铺满相框
        for turn in stride(from: -180.0, through: 180, by: 17) {
            let image = try shot(PictureCrop.Photo(turn: turn, x: 0, y: 100))
            XCTAssertFalse(corners(image).contains("白"), "\(turn)")
        }
    }

    func testCropOptionsAreParsedStrictly() throws {
        XCTAssertEqual(PictureCrop.Photo("1.5,-20,30,40,circle"), PictureCrop.Photo(zoom: 1.5, turn: -20, x: 30, y: 40, shape: .circle))
        for text in ["", "1,2,3,4", "1,2,3,4,star", "nan,0,50,50,rect", "a,0,50,50,rect"] { XCTAssertNil(PictureCrop.Photo(text), text) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("crop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("a.png"), secret = folder.appendingPathComponent("b.txt")
        try quadrants(url)
        try Data("秘密".utf8).write(to: secret)
        let html = { (address: String) in String(decoding: ImageEmbedder.clipboardHTML("<img src=\"\(address)\">"), as: UTF8.self) }
        XCTAssertTrue(html(url.absoluteString + "#mp-turn=90").contains("data:image/png;base64,"))
        XCTAssertTrue(html(url.absoluteString + "#mp-photo=1,0,50,50,circle").contains("data:image/png;base64,"))
        // 参数不对时照常内嵌原图
        XCTAssertTrue(html(url.absoluteString + "#mp-photo=x").contains("data:image/png;base64,"))
        XCTAssertFalse(html(secret.absoluteString + "#mp-turn=90").contains("base64"))
    }
}

/// 工具栏按钮大小一致，悬停说明能显示出来
@MainActor
final class ToolbarHintTests: XCTestCase {
    private struct Host: View {
        @State var document = EditableTextDocument()
        let session: MarkdownSession
        var body: some View { MarkdownView(document: $document, fileURL: nil, session: session) }
    }

    func testToolbarIsEvenAndEveryToolHasAHint() async throws {
        _ = NSApplication.shared
        let session = MarkdownSession(templateURL: WebScriptTestCase.template)
        let host = NSHostingView(rootView: Host(session: session))
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentRect: NSRect(x: -4000, y: 0, width: 1040, height: 500), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func hints(_ view: NSView) -> [HintView] { view.subviews.flatMap { ($0 as? HintView).map { [$0] } ?? hints($0) } }
        var tools: [HintView] = []
        for _ in 0..<100 {
            tools = (window.toolbar?.items ?? []).compactMap(\.view).flatMap(hints)
            if tools.count >= 6, tools.allSatisfy({ $0.bounds.width > 0 }) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let frames = tools.map { ($0.text, $0.convert($0.bounds, to: nil)) }
        let right = frames.filter { frame in ["文档大纲", "切换为", "复制为富文本", "导出 PDF"].contains { frame.0.hasPrefix($0) } }.sorted { $0.1.minX < $1.1.minX }
        XCTAssertEqual(Set(right.map { Int($0.1.width.rounded()) }).count, 1, "\(right)")
        XCTAssertEqual(Set(zip(right, right.dropFirst()).map { Int(($1.1.minX - $0.1.maxX).rounded()) }), [4], "\(right)")
        for name in ["文件夹侧栏", "只读预览", "文档大纲", "切换为", "复制为富文本", "导出 PDF"] { XCTAssertTrue(tools.contains { $0.text.contains(name) }, name) }
        XCTAssertGreaterThanOrEqual(hints(host).count, 15)

        // 停留后显示在按钮下方，离开即收起
        let tool = try XCTUnwrap(tools.first { $0.text.hasPrefix("文档大纲") })
        let event = try XCTUnwrap(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        tool.mouseEntered(with: event)
        XCTAssertNil(HintPanel.shared.visibleText)
        for _ in 0..<60 where HintPanel.shared.visibleText == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(HintPanel.shared.visibleText, "文档大纲  ⇧⌘O")
        XCTAssertLessThan(HintPanel.shared.frame.maxY, window.convertToScreen(tool.convert(tool.bounds, to: nil)).minY)
        // 移到相邻按钮立即切换
        tool.mouseExited(with: event)
        let next = try XCTUnwrap(tools.first { $0.text.hasPrefix("复制为富文本") })
        next.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(HintPanel.shared.visibleText?.hasPrefix("复制为富文本"), true)
        next.mouseExited(with: event)
        XCTAssertNil(HintPanel.shared.visibleText)
    }
}
