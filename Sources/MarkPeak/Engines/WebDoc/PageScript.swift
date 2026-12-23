import Foundation

/// 注入网页的脚本，运行在与网页隔离的环境里：网页自己的脚本一律不执行，它仍然可用
enum PageScript {
    static let source = #"""
    (() => {
      const style = document.createElement('style');
      document.documentElement.append(style);
      const marks = '::highlight(ap-hit){background-color:#ffd60a73;color:inherit}::highlight(ap-now){background-color:#ff9f0a;color:#000}';
      style.textContent = marks;
      const post = (message) => webkit.messageHandlers.page.postMessage(message);
      const room = () => Math.max(0, document.documentElement.scrollHeight - innerHeight);
      let timer = 0;
      addEventListener('scroll', () => {
        if (!timer) timer = setTimeout(() => { timer = 0; post({ scroll: AP.position() }); }, 200);
      }, { passive: true });
      addEventListener('keydown', (event) => {
        if (event.metaKey || event.altKey || event.ctrlKey || event.shiftKey) return;
        if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') post({ turn: event.key === 'ArrowLeft' ? -1 : 1 });
      });
      const BLOCKS = 'p,div,li,td,th,h1,h2,h3,h4,h5,h6,section,article,blockquote,pre,dt,dd,figcaption,body';
      window.AP = {
        hits: [],
        theme(css) { style.textContent = marks + css; },
        position() { return room() > 0 ? Math.min(1, Math.max(0, scrollY / room())) : 0; },
        restore(value) { scrollTo(0, value * room()); },
        anchor(id) {
          const target = id && (document.getElementById(id) || document.getElementsByName(id)[0]);
          if (target) target.scrollIntoView(); else scrollTo(0, 0);
          return this.position();
        },
        broken() { return !!document.querySelector('parsererror'); },
        // 把相邻的文字接起来找，跨越粗体、链接的词也能找到；不同段落之间用换行隔开
        find(query) {
          this.hits = [];
          globalThis.CSS?.highlights?.clear();
          getSelection().removeAllRanges();
          if (!query || !document.body) return 0;
          const nodes = [], starts = []; let text = '', block = null;
          const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          for (let node = walker.nextNode(); node; node = walker.nextNode()) {
            const parent = node.parentElement;
            if (!parent || /^(script|style|template|title)$/i.test(parent.localName)) continue;
            const owner = parent.closest(BLOCKS);
            if (owner !== block) { text += '\n'; block = owner; }
            nodes.push(node); starts.push(text.length); text += node.data;
          }
          const locate = (offset, end) => {
            let low = 0, high = nodes.length;
            while (low < high) { const middle = (low + high) >> 1; if (end ? starts[middle] < offset : starts[middle] <= offset) low = middle + 1; else high = middle; }
            return [nodes[low - 1], Math.min(nodes[low - 1].data.length, offset - starts[low - 1])];
          };
          const pattern = new RegExp(query.trim().split(/\s+/).map((word) => word.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')).join('[ \\t\\u00a0]+'), 'gi');
          for (let match = pattern.exec(text); match && this.hits.length < 5000; match = pattern.exec(text)) {
            if (!match[0]) { pattern.lastIndex++; continue; }
            const range = document.createRange();
            range.setStart(...locate(match.index, false));
            range.setEnd(...locate(match.index + match[0].length, true));
            if (range.getClientRects().length) this.hits.push(range);
          }
          if (globalThis.Highlight && CSS.highlights) CSS.highlights.set('ap-hit', new Highlight(...this.hits));
          return this.hits.length;
        },
        go(index) {
          const range = this.hits[index];
          if (!range) return;
          if (globalThis.Highlight && CSS.highlights) {
            const now = new Highlight(range);
            now.priority = 1;
            CSS.highlights.set('ap-now', now);
          } else { getSelection().removeAllRanges(); getSelection().addRange(range); }
          const box = range.getBoundingClientRect();
          if (box.top < 40 || box.bottom > innerHeight - 40 || box.left < 0 || box.right > innerWidth) {
            range.startContainer.parentElement.scrollIntoView({ block: 'nearest', inline: 'nearest' });
            scrollBy(0, range.getBoundingClientRect().top - innerHeight / 3);
          }
        },
      };
    })();
    """#

    /// 电子书的排版：纸面颜色和版心跟随阅读设置，深色下统一文字颜色，书里写死的黑字才看得见
    @MainActor static func bookStyle(_ style: ReadingSettings) -> String {
        func hex(_ value: UInt32) -> String { String(format: "#%06X", value) }
        let light = style.style.theme.light, dark = style.style.theme.dark
        return """
        :root{color-scheme:light dark}
        html{background:\(hex(light.paper)) !important}
        body{box-sizing:border-box !important;max-width:\(Int(style.style.width))px !important;width:auto !important;margin:0 auto !important;padding:36px 40px 80px !important;background:transparent !important;color:\(hex(light.text));font-size:\(style.style.fontSize)px;line-height:\(style.style.lineHeight)}
        img,svg,video,table{max-width:100% !important}img{height:auto !important;max-height:92vh;object-fit:contain}
        pre{white-space:pre-wrap}
        @media (prefers-color-scheme:dark){html{background:\(hex(dark.paper)) !important}body,body *{color:\(hex(dark.text)) !important;background-color:transparent !important}a,a *{color:\(hex(dark.accent)) !important}}
        """
    }
}
