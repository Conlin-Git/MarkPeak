/* Word 文档页：docx-preview 还原版面，旧格式显示原生端转好的 HTML；提供目录、查找、缩放和转 Markdown */
window.Word = (() => {
  const root = document.getElementById('document');
  const post = (type, info = {}) => window.webkit?.messageHandlers?.office?.postMessage({ type, ...info });
  let headings = [], zoom = 0, search = { query: '', ranges: [], index: -1 };

  async function load({ url, kind, state }) {
    const response = await fetch(url);
    if (!response.ok) throw new Error('unreadable');
    if (kind === 'docx') {
      const styles = document.getElementById('styles');
      const doc = await docx.renderAsync(await response.arrayBuffer(), root, styles, {
        className: 'docx', ignoreLastRenderedPageBreak: false, renderAltChunks: false, experimental: true, renderComments: false,
      });
      clean(root);
      // 有些软件生成的文档没写纸张大小，或写成 0，按 A4 显示
      for (const page of root.querySelectorAll('section.docx')) if (!(parseFloat(page.style.width) > 0)) Object.assign(page.style, { width: '595.3pt', minHeight: '841.9pt', padding: page.style.padding || '72pt 90pt' });
      headings = outline(doc);
    } else {
      // 只取样式和正文，放进自己的纸面
      const source = new DOMParser().parseFromString(await response.text(), 'text/html'), page = document.createElement('div');
      page.className = 'plain';
      page.append(...source.querySelectorAll('style'), ...source.body.childNodes);
      clean(page);
      for (const image of page.querySelectorAll('img')) { if (image.dataset.picture) image.src = `${url}image/${image.dataset.picture}`; else image.remove(); }
      root.replaceChildren(page);
      headings = [];
    }
    zoom = state?.zoom ?? 0;
    fit();
    if (state) scrollTo(state.x, state.y);
    remember();
    return { outline: headings.map(({ level, text }) => ({ level, text })), characters: root.textContent.length };
  }

  /** 文件里的内容不能带脚本、外部框架或可疑链接 */
  function clean(node) {
    node.querySelectorAll('script, iframe, frame, object, embed, form, link, meta, base').forEach((el) => el.remove());
    for (const el of node.querySelectorAll('*')) for (const { name } of Array.from(el.attributes)) if (/^on|^srcdoc$/i.test(name)) el.removeAttribute(name);
    for (const el of node.querySelectorAll('a[href], [*|href]')) {
      if (el.tagName.toLowerCase() !== 'a') continue;
      // SVG 里的链接还可以写成 xlink:href，两种都要查
      for (const link of Array.from(el.attributes)) if (link.localName === 'href' && !/^(https?:|mailto:|#.)/i.test(link.value.trim())) el.removeAttributeNode(link);
    }
  }

  /** 按样式的大纲级别或“标题 N”样式名找出标题 */
  function outline(doc) {
    const levels = new Map();
    for (const style of doc.stylesPart?.styles ?? []) {
      const named = /^(?:heading|标题)\s*([1-9])$/i.exec(style.name ?? ''), level = named ? +named[1] : style.paragraphProps?.outlineLevel < 9 ? style.paragraphProps.outlineLevel + 1 : 0;
      if (level && style.cssName) levels.set(style.cssName, level);
    }
    if (!levels.size) return [];
    return Array.from(root.querySelectorAll('article p')).flatMap((node) => {
      const name = Array.from(node.classList).find((item) => levels.has(item)), text = node.textContent.replace(/\s+/g, ' ').trim();
      return name && text ? [{ node, level: levels.get(name), text }] : [];
    });
  }
  function jump(index) { headings[index]?.node.scrollIntoView({ block: 'start' }); scrollBy(0, -16); remember(); }

  // ---- 缩放和位置 ----

  const natural = () => { const page = root.querySelector('section.docx, .plain'); return page ? page.offsetWidth : 794; };
  /** 0 表示自动：窗口放不下整页时缩到页宽，放得下时按实际大小 */
  function fit() {
    root.style.zoom = 1;
    const scale = zoom || Math.min(1, Math.max(0.3, (innerWidth - 48) / natural()));
    root.style.zoom = scale;
    return scale;
  }
  function scale(step) {
    const now = +root.style.zoom || 1, middle = (scrollY + innerHeight / 2) / Math.max(1, document.documentElement.scrollHeight);
    zoom = step === 0 ? 1 : Math.min(4, Math.max(0.3, Math.round(now * (step > 0 ? 1.1 : 1 / 1.1) * 100) / 100));
    fit();
    scrollTo(scrollX, middle * document.documentElement.scrollHeight - innerHeight / 2);
    remember();
    return Math.round(zoom * 100);
  }
  const remember = () => post('state', { state: JSON.stringify({ x: scrollX, y: scrollY, zoom }) });
  addEventListener('scroll', remember, { passive: true });
  addEventListener('resize', () => { if (!zoom) fit(); });

  // ---- 查找 ----

  const LIMIT = 5000;
  const BLOCK = 'p, li, td, th, div, section, header, footer, h1, h2, h3, h4, h5, h6';
  function find(query) {
    const nodes = [];
    let text = '', last = null;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, { acceptNode: (node) => (node.parentElement.closest('style') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT) });
    // 一句话常被拆成很多段，拼起来找；段落之间隔开，不跨段匹配
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const block = node.parentElement.closest(BLOCK);
      if (block !== last) { text += '\0'; last = block; }
      nodes.push({ node, start: text.length });
      text += node.data;
    }
    // 个别字符转小写后长度会变，那时按原样比较，位置才对得上
    const lower = text.toLowerCase(), same = lower.length === text.length, all = same ? lower : text, wanted = same ? query.toLowerCase() : query;
    const ranges = [];
    let cursor = 0;
    const locate = (at) => { while (cursor + 1 < nodes.length && nodes[cursor + 1].start <= at) cursor++; return [nodes[cursor].node, at - nodes[cursor].start]; };
    if (wanted) for (let at = all.indexOf(wanted); at >= 0 && ranges.length < LIMIT; at = all.indexOf(wanted, at + wanted.length)) {
      const range = new Range();
      range.setStart(...locate(at));
      const [node, offset] = locate(at + wanted.length - 1);
      range.setEnd(node, offset + 1);
      ranges.push(range);
    }
    search = { query, ranges, index: ranges.findIndex((range) => range.getBoundingClientRect().bottom > 0) };
    if (search.index < 0 && ranges.length) search.index = 0;
    paint();
    return status();
  }
  function step(by) {
    if (search.ranges.length) { search.index = (search.index + by + search.ranges.length) % search.ranges.length; paint(); }
    return status();
  }
  function paint() {
    const current = search.ranges[search.index];
    if (window.Highlight && CSS.highlights) {
      CSS.highlights.set('found', new Highlight(...search.ranges));
      if (current) { const top = new Highlight(current); top.priority = 1; CSS.highlights.set('current', top); } else CSS.highlights.delete('current');
    } else if (current) getSelection().setBaseAndExtent(current.startContainer, current.startOffset, current.endContainer, current.endOffset);
    if (!current) return;
    const box = current.getBoundingClientRect();
    if (box.top < 60 || box.bottom > innerHeight - 40) scrollBy(0, box.top - innerHeight / 3);
    if (box.left < 0 || box.right > innerWidth) scrollBy(box.left - innerWidth / 3, 0);
  }
  const status = () => ({ index: search.index + 1, count: search.ranges.length, limited: search.ranges.length >= LIMIT });
  function clearFind() { search = { query: '', ranges: [], index: -1 }; window.CSS?.highlights?.clear(); }

  // ---- 打印 ----

  /** 打印前按纸面排版。返回纸张大小和页边距（磅） */
  function beginPrint() {
    root.style.zoom = 0.75; // 网页的 96 像素对应纸面的 72 磅
    const pages = Array.from(root.querySelectorAll('section.docx')), first = pages[0];
    if (!first) return { width: 595, height: 842, margins: [54, 60, 54, 60] };
    const style = getComputedStyle(first), px = (name) => (parseFloat(style[name]) || 0) * 0.75;
    const width = px('width'), height = px('minHeight') || 842;
    // 每节都不超过一页，说明原文记录了分页位置，原样打印
    const paged = pages.every((page) => page.offsetHeight <= parseFloat(getComputedStyle(page).minHeight) + 4);
    document.body.classList.toggle('flowing', !paged);
    return { width, height, margins: paged ? [0, 0, 0, 0] : [px('paddingTop'), px('paddingRight'), px('paddingBottom'), px('paddingLeft')] };
  }
  function endPrint() { document.body.classList.remove('flowing'); fit(); }

  // ---- 转 Markdown ----

  const script = (src) => new Promise((done, fail) => { const el = document.createElement('script'); el.src = src; el.onload = done; el.onerror = () => fail(new Error('缺少转换组件')); document.head.append(el); });
  const MONO = /^(menlo|monaco|consolas|courier|courier new|sf mono|sfmono-regular|source code pro|jetbrains mono|fira code|cascadia)/i;
  const STYLES = [
    "p[style-name='Title'] => h1:fresh", "p[style-name='Subtitle'] => p:fresh > em", ...[1, 2, 3, 4, 5, 6].map((n) => `p[style-name='标题 ${n}'] => h${n}:fresh`),
    ...['Quote', 'Intense Quote', 'Block Text', '引用'].map((name) => `p[style-name='${name}'] => blockquote > p:fresh`),
    ...['Code Block', 'Code', 'Source Code', 'HTML Preformatted', 'Plain Text', 'AnyPeakCode'].map((name) => `p[style-name='${name}'] => pre:separator('\\n')`),
    ...['Code Text', 'HTML Code', 'Verbatim Char', 'Code Char', 'AnyPeakCode'].map((name) => `r[style-name='${name}'] => code`), 'strike => s',
  ];

  /** 没有代码样式、只用了等宽字体的文字也当代码 */
  function markCode(element) {
    if (element.children) element = { ...element, children: element.children.map(markCode) };
    if (element.type === 'run' && !element.styleName && MONO.test(element.font ?? '')) return { ...element, styleName: 'AnyPeakCode' };
    if (element.type === 'paragraph' && (!element.styleName || /^normal$/i.test(element.styleName)) && !element.numbering) {
      const runs = element.children.filter((child) => child.type === 'run' && child.children.length);
      if (runs.length && runs.length === element.children.filter((child) => child.type !== 'bookmarkStart').length && runs.every((run) => run.styleName === 'AnyPeakCode')) return { ...element, styleName: 'AnyPeakCode', children: runs.map((run) => ({ ...run, styleName: null })) };
    }
    return element;
  }

  /** prefix：图片地址的前半部分，后面接序号和扩展名 */
  async function convert({ url, prefix }) {
    if (!window.mammoth) { await script('mammoth.browser.min.js'); await script('markdown.js'); }
    const images = [], names = new Map();
    const result = await mammoth.convertToHtml({ arrayBuffer: await (await fetch(url)).arrayBuffer() }, {
      styleMap: STYLES, transformDocument: markCode, ignoreEmptyParagraphs: true,
      convertImage: mammoth.images.imgElement(async (image) => {
        const bytes = new Uint8Array(await image.readAsArrayBuffer()), parts = [];
        for (let i = 0; i < bytes.length; i += 32768) parts.push(String.fromCharCode.apply(null, bytes.subarray(i, i + 32768)));
        const data = parts.join(''), known = names.get(data);
        if (known) return { src: known };
        const type = { 'image/jpeg': 'jpg', 'image/jpg': 'jpg', 'image/png': 'png', 'image/gif': 'gif', 'image/tiff': 'tiff', 'image/bmp': 'bmp', 'image/webp': 'webp', 'image/svg+xml': 'svg', 'image/x-emf': 'emf', 'image/x-wmf': 'wmf' }[image.contentType] ?? 'png';
        const src = `${prefix}${images.length + 1}.${type}`;
        images.push({ src, data }); names.set(data, src);
        return { src };
      }),
    });
    return { markdown: toMarkdown(result.value, (src) => src), images };
  }

  return { load, jump, scale, find, step, clearFind, beginPrint, endPrint, convert, theme: ({ back }) => document.documentElement.style.setProperty('--back', back) };
})();
