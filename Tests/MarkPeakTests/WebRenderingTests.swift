import AppKit
import WebKit
import XCTest

@MainActor
final class WebRenderingTests: XCTestCase {
    private func open(legacyFind: Bool = false) async throws -> WKWebView {
        _ = NSApplication.shared
        let config = WKWebViewConfiguration()
        let hook = """
        if (\(legacyFind)) Object.defineProperty(window, 'Highlight', { value: undefined });
        const observed = { count: 0 };
        Object.defineProperty(window, 'highlightCalls', { get: () => observed.count });
        document.addEventListener('load', (event) => {
          if (!event.target.src?.endsWith('highlight.min.js')) return;
          const original = hljs.highlight;
          hljs.highlight = (...args) => { observed.count++; return original(...args); };
        }, true);
        """
        config.userContentController.addUserScript(WKUserScript(source: hook, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 850, height: 640), configuration: config)
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/web/index.html")
        web.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        for _ in 0..<120 {
            if (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!window.MarkPeak")) as? Bool == true { return web }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        throw NSError(domain: "WebRenderingTests.load", code: 1)
    }

    private func check(_ web: WKWebView, _ script: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let result: String = try await withCheckedThrowingContinuation { continuation in
            web.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { value in
                continuation.resume(with: value.map { $0 as? String ?? "empty result" })
            }
        }
        XCTAssertEqual(result, "ok", file: file, line: line)
    }

    func testCommonHTMLSearchAndUndo() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          const tail = '\n\n<!-- note -->\n\n<kbd>X</kbd><br>next\n\n![abc](pic.png)';
          MarkPeak.render('first' + tail, 'file:///tmp/', false, 1);
          if (window.hljs || window.katex || window.mermaid) return 'eager loading';
          const img = root.querySelector('img');
          MarkPeak.render('changed' + tail, 'file:///tmp/', false, 2);
          if (!img || img !== root.querySelector('img')) return 'replaced image';
          MarkPeak.render('hit '.repeat(24000), '', false, 3);
          if (MarkPeak.find('hit').count !== 5001) return 'limit';
          MarkPeak.closeFind(false);
          MarkPeak.render('- [ ] task', 'file:///tmp/', true, 4);
          const li = root.querySelector('li');
          const sel = getSelection();
          sel.collapse(li.lastChild, 1);
          MarkPeak.format('task');
          if (root.querySelector('.task-list')) return 'list marker';
          MarkPeak.undo();
          if (!root.querySelector('.task-item')) return 'undo';
          MarkPeak.redo();
          if (root.querySelector('.task-list')) return 'redo';
          MarkPeak.render('[link](a.md)', 'file:///tmp/', true, 5);
          sel.collapse(root.querySelector('a').firstChild, 1);
          MarkPeak.linkInfo();
          MarkPeak.applyLink('b.md#section');
          if (root.querySelector('a').href !== 'file:///tmp/b.md#section') return 'relative';
          if (!MarkPeak.editSnapshot(5).markdown.includes('(b.md#section)')) return 'link writeback';
          return 'ok';
          """#)
    }

    func testTextDropCompositionAndMathRetry() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          for (const editable of [false, true]) {
            MarkPeak.render('hello', '', editable, editable ? 2 : 1);
            const drop = new Event('drop', { bubbles: true, cancelable: true });
            if (!root.dispatchEvent(drop)) return 'text drop swallowed';
          }
          root.dispatchEvent(new CompositionEvent('compositionstart', {bubbles:true}));
          const undo = new KeyboardEvent('keydown', {key:'z', metaKey:true, bubbles:true, cancelable:true});
          if (!root.dispatchEvent(undo)) return 'IME undo swallowed';
          root.dispatchEvent(new CompositionEvent('compositionend', {bubbles:true}));
          MarkPeak.render('$10 到 $20', '', false, 3);
          if (document.querySelector('script[src*="katex"]')) return 'loaded for prices';
          const append = document.head.appendChild;
          document.head.appendChild = function(node) {
            if (node.src?.endsWith('katex.min.js')) {
              queueMicrotask(() => node.onerror(new Event('error')));
              return node;
            }
            return append.call(this, node);
          };
          MarkPeak.render('$x$', '', false, 4);
          await new Promise(resolve => setTimeout(resolve, 10));
          document.head.appendChild = append;
          MarkPeak.render('$10 到 $20 和 $x^2$', '', false, 5);
          for (let i = 0; i < 100 && !root.querySelector('.katex'); i++)
            await new Promise(resolve => setTimeout(resolve, 20));
          if (root.querySelectorAll('.katex').length !== 1) return 'math retry or price';
          const copied = MarkPeak.richCopy(false).text;
          return copied.trim() === '$10 到 $20 和 x^2' ? 'ok' : copied;
          """#)
    }

    func testLazyHighlightWaitsForCaretAndPreservesSource() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          const text = '```js\nconst a = 1;\n```\n\nend';
          MarkPeak.render(text, '', true, 1);
          const code = root.querySelector('pre code');
          getSelection().collapse(code.firstChild, 1);
          for (let i = 0; !window.hljs && i < 100; i++) await new Promise(resolve => setTimeout(resolve, 10));
          if (code.querySelector('span')) return 'caret disturbed';
          getSelection().collapse(root.querySelector('p').firstChild, 0);
          for (let i = 0; !code.querySelector('span') && i < 100; i++)
            await new Promise(resolve => setTimeout(resolve, 10));
          if (!code.querySelector('span')) return 'missing highlight';
          return MarkPeak.editSnapshot(1).markdown === text ? 'ok' : 'changed source';
          """#)
    }

    func testOfflinePreviewAndSourcePreservation() async throws {
        let web = try await open()
        try await check(web, #"""
          const text = '# 标题\n\n$x^2$\n\n```mermaid\ngraph TD\nA-->B\n```';
          MarkPeak.render(text, '', false, 1);
          const root = document.getElementById('content');
          for (let i = 0; i < 150 && !root.querySelector('.code-block svg'); i++)
            await new Promise(resolve => setTimeout(resolve, 30));
          if (!root.querySelector('.katex')) return 'math';
          if (!root.querySelector('.code-block svg')) return 'diagram';
          MarkPeak.setMode(true);
          return !root.querySelector('.katex') && root.querySelector('pre') && MarkPeak.editSnapshot(1).markdown === text ? 'ok' : 'source';
          """#)
    }

    func testReuseCodeCacheShiftedMappingsAndGlobalReferences() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          const base = 'file:///tmp/one/';
          const tail = '\n\n- [ ] a\n  1. [x] b\n\n```js\nconst x = 1;\n```\n\n[go][ref]\n\n[ref]: foo.md\n';
          MarkPeak.render('first' + tail, base, false, 1);
          for (let i = 0; !window.hljs && i < 100; i++) await new Promise(resolve => setTimeout(resolve, 10));
          const list = root.querySelector('ul');
          const code = root.querySelector('pre code');
          const link = root.querySelector('a');
          if (root.querySelectorAll('.task-list').length !== 2 || root.querySelectorAll('.task-item').length !== 2) return 'nested lists';
          const line = Number(list.dataset.line);
          MarkPeak.render('first\n\nnew' + tail, base, false, 2);
          if (root.querySelector('ul') !== list || root.querySelector('pre code') !== code) return 'replaced stable nodes';
          if (Number(list.dataset.line) !== line + 2 || Number(list.querySelector('ol').dataset.line) !== line + 3) return 'stale line map';
          if (highlightCalls !== 1) return 'repeated highlight ' + highlightCalls;
          MarkPeak.render('first\n\nnew' + tail.replace('foo.md', 'bar.md'), base, false, 3);
          if (root.querySelector('a').href !== base + 'bar.md' || root.querySelector('a') === link) return 'global reference';
          MarkPeak.render('first\n\nnew' + tail, 'file:///tmp/two/', false, 4);
          if (root.querySelector('a').href !== 'file:///tmp/two/foo.md') return 'base URL';
          MarkPeak.render('# A\n\n# A\n\n# B', '', true, 5);
          const second = root.children[1];
          MarkPeak.render('# Z\n\n# A\n\n# B', '', true, 6);
          if (root.children[1].id !== 'a' || root.children[1] === second) return 'duplicate heading ID';
          root.firstElementChild.textContent = 'stale visual edit';
          MarkPeak.render('# Z\n\n# A\n\n# C', '', true, 7);
          if (root.firstElementChild.textContent !== 'Z') return 'reused dirty DOM';
          MarkPeak.render('<div><em>raw</em></div>\n\nbody', '', false, 8);
          if (!root.querySelector('.mp-raw em')) return 'embedded HTML';
          MarkPeak.render('plain', '', false, 9);
          if (root.textContent.trim() !== 'plain' || root.childElementCount !== 1) return 'raw to plain';
          return 'ok';
          """#)
    }

    func testSearchAcrossInlineNodesReuseAndLegacyFallback() async throws {
        for legacy in [false, true] {
            let web = try await open(legacyFind: legacy)
            try await check(web, #"""
              const root = document.getElementById('content');
              MarkPeak.render('ab**cd**ef\n\nab**cd**ef\n\n```js\nx\n```', '', true, 1);
              const before = root.innerHTML;
              const walker = document.createTreeWalker.bind(document);
              let scans = 0;
              document.createTreeWalker = (...args) => { scans++; return walker(...args); };
              let info = MarkPeak.find('BCDE');
              if (info.count !== 2 || info.index !== 1) return 'inline count';
              if (window.Highlight) {
                if (root.innerHTML !== before || !CSS.highlights.has('mp-current')) return 'intrusive highlight';
                MarkPeak.find('bc'); MarkPeak.find('bcde');
                if (scans !== 1) return 'rebuilt search index ' + scans;
              }
              if (MarkPeak.findStep(1).index !== 2 || MarkPeak.findStep(1).index !== 1) return 'next wrap';
              if (MarkPeak.findStep(-1).index !== 2) return 'previous wrap';
              MarkPeak.closeFind(true);
              if (getSelection().toString() !== 'bcde' || !root.children[1].contains(getSelection().anchorNode)) return 'close selection';
              if (root.querySelector('mark.mp-find') || root.innerHTML !== before) return 'search cleanup';
              if (MarkPeak.find('复制').count !== 0 || MarkPeak.find('efab').count !== 0) return 'controls/cross paragraph';
              MarkPeak.find('abc');
              root.children[0].textContent = 'replaced';
              await Promise.resolve();
              if (MarkPeak.findStep(1).count !== 1) return 'edit invalidation';
              MarkPeak.closeFind(false);
              MarkPeak.render('word '.repeat(5000) + 'word after', '', false, 2);
              window.scrollTo(0, 0);
              if (MarkPeak.find('word').count !== 5001 || MarkPeak.findStep(-1).index !== 5001) return 'overflow';
              if (MarkPeak.findStep(-1).index !== 5000 || MarkPeak.findStep(1).index !== 5001) return 'batch navigation';
              MarkPeak.closeFind(true);
              const selected = getSelection().getRangeAt(0);
              return selected.toString() === 'word' && selected.startOffset === 5000 * 5 ? 'ok' : 'dense selection';
              """#)
        }
    }
    func testBaseTagCannotRedirectScripts() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          const text = '<base href="file:///tmp/evil/">\n\n公式 $x^2$ ![图](img/a.png)\n\n```js\nconst a = 1;\n```\n\n```mermaid\ngraph TD\nA-->B\n```\n';
          MarkPeak.render(text, 'file:///tmp/doc/', false, 1);
          if (!root.querySelector('base')) return '测试文稿里应有 base 标签';
          if (!document.baseURI.endsWith('/web/index.html')) return '基准地址被改成 ' + document.baseURI;
          for (let i = 0; i < 200 && !(root.querySelector('.katex') && root.querySelector('.mp-diagram svg') && root.querySelector('.hljs span')); i++)
            await new Promise(resolve => setTimeout(resolve, 30));
          if (!root.querySelector('.katex')) return '公式';
          if (!root.querySelector('.mp-diagram svg')) return '图表';
          if (!root.querySelector('.hljs span')) return '高亮';
          const scripts = Array.from(document.scripts, (s) => s.src).filter((src) => src.includes('evil'));
          if (scripts.length) return '从别处加载了脚本 ' + scripts;
          return root.querySelector('img').src === 'file:///tmp/doc/img/a.png' ? 'ok' : root.querySelector('img').src;
          """#)
    }

    func testInsertingManyBlocksDoesNotTrackThePosition() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          const lines = (from, to) => Array.from({ length: to - from }, (_, i) => '第 ' + (from + i) + ' 段').join('\n\n') + '\n\n';
          const ranges = [];
          const create = Document.prototype.createRange;
          Document.prototype.createRange = function () { const range = create.call(this); ranges.push(range); return range; };
          const insert = Node.prototype.insertBefore;
          let slow = 0;
          // 有 Range 停在插入点时，WebKit 每插一个节点都要从头数一遍位置
          Node.prototype.insertBefore = function (node, before) {
            if (this === root && node.childNodes.length > 1 && ranges.some((r) => r.startContainer === root || r.endContainer === root)) slow++;
            return insert.call(this, node, before);
          };
          for (const [name, next] of [['追加', lines(0, 60)], ['中间插入', lines(0, 10) + lines(100, 140) + lines(10, 60)], ['中间删除', lines(0, 10) + lines(30, 60)]]) {
            MarkPeak.render(lines(0, 30), '', false, 1);
            MarkPeak.render(next, '', false, 2);
            const shown = root.innerHTML;
            root.replaceChildren();
            MarkPeak.render(next, '', false, 3);
            if (shown !== root.innerHTML) return name + '：和整篇渲染不一致';
          }
          return slow ? '插入时仍有 Range 停在正文里 ' + slow : 'ok';
          """#)
    }

    func testLongDocumentScrollAndVisibleHighlights() async throws {
        let web = try await open()
        try await check(web, #"""
          const root = document.getElementById('content');
          const frames = new Map();
          let id = 0;
          window.requestAnimationFrame = (cb) => { frames.set(++id, cb); return id; };
          window.cancelAnimationFrame = (n) => frames.delete(n);
          function scrollFrame() {
            window.dispatchEvent(new Event('scroll'));
            const work = Array.from(frames.values());
            frames.clear();
            work.forEach((cb) => cb(0));
          }
          const text = Array.from({length: 2400}, (_, i) => 'item ' + i).join('\n\n');
          MarkPeak.render(text, '', false, 1);
          const rect = Element.prototype.getBoundingClientRect;
          let reads = 0;
          Element.prototype.getBoundingClientRect = function () { reads++; return rect.call(this); };
          MarkPeak.scrollToLine(4500, false);
          scrollFrame();
          if (Math.abs(MarkPeak.anchor() - 4500) > 0.1) return 'anchor ' + MarkPeak.anchor() + ' scroll ' + scrollY;
          if (reads > 40) return 'long scan ' + reads;
          reads = 0;
          scrollFrame();
          if (reads > 8) return 'repeated scan ' + reads;
          Element.prototype.getBoundingClientRect = rect;
          const info = MarkPeak.find('item');
          if (info.count !== 2400 || info.index < 2200) return 'visible first match ' + JSON.stringify(info);
          if (window.Highlight) {
            // 后台 WKWebView 可能暂停渲染帧；交给真实 IntersectionObserver
            // 一轮投递，随后直接检查 WebKit 注册的高亮范围。
            for (let i = 0; i < 50 && !CSS.highlights.has('mp-find'); i++)
              await new Promise((resolve) => setTimeout(resolve, 20));
            const hits = CSS.highlights.get('mp-find');
            if (!hits || !(hits.size > 0 && hits.size < 100)) return 'visible paints ' + hits?.size;
          }
          MarkPeak.closeFind(true);
          if (getSelection().toString() !== 'item') return 'current selection';
          MarkPeak.scrollToLine(-1, false); scrollFrame();
          if (MarkPeak.anchor() !== -1) return 'top';
          if (window.Highlight) {
            MarkPeak.render('word '.repeat(5000), '', false, 2);
            MarkPeak.find('word');
            for (let i = 0; i < 50 && !CSS.highlights.has('mp-find'); i++)
              await new Promise((resolve) => setTimeout(resolve, 20));
            const visible = CSS.highlights.get('mp-find')?.size;
            if (!(visible > 0 && visible < 1500)) return 'single paragraph highlights ' + visible;
            MarkPeak.findStep(-1);
            scrollFrame();
            MarkPeak.closeFind(true);
            if (getSelection().getRangeAt(0).startOffset !== 4999 * 5) return 'dense navigation';
          }
          return 'ok';
          """#)
    }

}
