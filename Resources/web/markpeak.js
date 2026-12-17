// MarkPeak 渲染脚本：Markdown → HTML、源码行号映射、代码块复制、带格式复制用的内联样式。
(() => {
  'use strict';

  // 节点在用到时再取：脚本在 <head> 中执行时 body 尚未解析
  const $content = () => document.getElementById('content');
  const $hint = () => document.getElementById('document-hint');
  const post = (msg) => { try { window.webkit.messageHandlers.markpeak.postMessage(msg); } catch (_) { /* 非 App 环境 */ } };
  const escapeHtml = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const fenceLang = (info) => (info || '').trim().split(/\s+/)[0].toLowerCase();
  // 每窗口限定缓存的文本总量及条目数，大型单个代码块直接走常规渲染。
  const highlights = new Map();
  const highlightBudget = 512 * 1024;
  let highlightSize = 0;
  function highlightedCode(code, lang) {
    const key = lang + '\0' + code;
    if (highlights.has(key)) {
      const html = highlights.get(key);
      highlights.delete(key);
      highlights.set(key, html);
      return html;
    }
    const html = hljs.highlight(code, { language: lang, ignoreIllegals: true }).value;
    const size = key.length + html.length;
    if (size <= highlightBudget) {
      while (highlights.size >= 128 || highlightSize + size > highlightBudget) {
        const oldest = highlights.keys().next().value;
        highlightSize -= oldest.length + highlights.get(oldest).length;
        highlights.delete(oldest);
      }
      highlights.set(key, html);
      highlightSize += size;
    }
    return html;
  }

  const md = window.markdownit({
    html: true,
    linkify: true,
    typographer: false,
    highlight(code, lang) {
      lang = fenceLang(lang);
      if (lang && lang !== 'mermaid' && !window.hljs) requestHighlight();
      if (lang && window.hljs && hljs.getLanguage(lang)) {
        try {
          const body = highlightedCode(code, lang);
          return `<pre><code class="hljs language-${escapeHtml(lang)}">${body}</code></pre>`;
        } catch (_) { /* 退回纯文本 */ }
      }
      return `<pre><code class="hljs">${escapeHtml(code)}</code></pre>`;
    },
  });

  // markdown-it 的图片说明会略过 text_special（转义字符和字符实体）。
  const renderAlt = md.renderer.renderInlineAsText;
  md.renderer.renderInlineAsText = function (tokens, options, env) {
    return renderAlt.call(this, tokens.map((t) => t.type === 'text_special' ? { ...t, type: 'text' } : t), options, env);
  };

  // 块级元素记录源码行号，用于编辑区与预览区滚动同步
  md.core.ruler.push('markpeak_source_lines', (state) => {
    const top = [];
    for (const t of state.tokens) {
      if (t.map && (t.nesting === 1 || t.type === 'hr')) t.attrSet('data-line', String(t.map[0]));
      if (state.env && state.env.editable && t.map && t.level === 0 && t.nesting !== -1) top.push(t);
    }
    // 所见即所得：顶层块记录源码行范围，未改动的块保存时原样写回
    if (!top.length) return;
    let lineCount = 1;
    for (let pos = -1; (pos = state.src.indexOf('\n', pos + 1)) >= 0;) lineCount++;
    top.forEach((t, i) => {
      t.attrSet('data-line', String(t.map[0]));
      t.attrSet('data-end', String(t.map[1]));
      t.attrSet('data-next', String(top[i + 1] ? top[i + 1].map[0] : lineCount));
    });
  });

  // 标题锚点（支持中文），重名追加序号
  const slugify = (s) => s.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, '').replace(/\s+/g, '-');
  md.core.ruler.push('markpeak_heading_ids', (state) => {
    const used = new Map();
    const tokens = state.tokens;
    for (let i = 0; i < tokens.length; i++) {
      if (tokens[i].type !== 'heading_open') continue;
      const inline = tokens[i + 1];
      const text = inline && inline.children ? inline.children.filter((c) => c.type === 'text' || c.type === 'code_inline').map((c) => c.content).join('') : '';
      let slug = slugify(text) || 'section';
      const n = used.get(slug) || 0;
      used.set(slug, n + 1);
      if (n) slug = `${slug}-${n}`;
      tokens[i].attrSet('id', slug);
    }
  });

  // GFM 任务列表：- [ ] / - [x]
  md.core.ruler.after('inline', 'markpeak_task_lists', (state) => {
    const tokens = state.tokens;
    const lists = [];
    for (let i = 0; i < tokens.length; i++) {
      const t = tokens[i];
      if (t.type === 'bullet_list_open' || t.type === 'ordered_list_open') lists[t.level] = t;
      if (i < 2 || t.type !== 'inline' || tokens[i - 1].type !== 'paragraph_open' || tokens[i - 2].type !== 'list_item_open') continue;
      const m = /^\[([ xX])\][ \t]/.exec(t.content);
      if (!m || !t.children.length || t.children[0].type !== 'text') continue;
      t.children[0].content = t.children[0].content.slice(4);
      const box = new state.Token('html_inline', '', 0);
      box.meta = { taskCheckbox: true };
      box.content = `<input type="checkbox" disabled${m[1] === ' ' ? '' : ' checked'}>`;
      t.children.unshift(box);
      tokens[i - 2].attrJoin('class', 'task-item');
      const list = lists[tokens[i - 2].level - 1];
      if (list && !list.attrGet('class')?.split(/\s+/).includes('task-list')) list.attrJoin('class', 'task-list');
    }
  });

  // 代码块外包一层：语言标签 + 复制按钮
  const fence = md.renderer.rules.fence;
  md.renderer.rules.fence = (tokens, idx, options, env, self) => {
    const t = tokens[idx];
    const lang = fenceLang(t.info);
    const editing = env && env.editable;
    const attrs = editing && t.attrGet('data-end')
      ? ` data-line="${t.attrGet('data-line')}" data-end="${t.attrGet('data-end')}" data-next="${t.attrGet('data-next')}"`
      : (t.map ? ` data-line="${t.map[0]}"` : '');
    const label = `<span class="code-lang" contenteditable="false">${escapeHtml(lang)}</span>`;
    const copy = '<button class="code-copy" type="button" title="复制这段代码" contenteditable="false">复制</button>';
    // fence 默认渲染会带上 token 的 attrs，这里清掉，只保留在外层
    const saved = t.attrs;
    t.attrs = null;
    const inner = fence(tokens, idx, options, env, self);
    t.attrs = saved;
    return `<div class="code-block"${attrs}>${label}${copy}${inner}</div>\n`;
  };

  // 所见即所得：原始 HTML 块不可编辑，原样保留
  const htmlBlock = md.renderer.rules.html_block;
  md.renderer.rules.html_block = (tokens, idx, options, env, self) => {
    const t = tokens[idx];
    const out = htmlBlock(tokens, idx, options, env, self);
    if (!(env && env.editable) || !t.attrGet('data-end')) return out;
    return `<div class="mp-raw" contenteditable="false" data-line="${t.attrGet('data-line')}" data-end="${t.attrGet('data-end')}"`
      + ` data-next="${t.attrGet('data-next')}" data-raw="${escapeHtml(t.content)}">${out}</div>\n`;
  };

  // 表格外包滚动容器
  md.renderer.rules.table_open = (tokens, idx, options, env, self) => `<div class="table-wrap">${self.renderToken(tokens, idx, options)}`;
  md.renderer.rules.table_close = (tokens, idx, options, env, self) => `${self.renderToken(tokens, idx, options)}</div>`;

  // YAML front matter 不渲染，但保留行数，保证行号映射不偏移
  const stripFrontMatter = (src) => src.replace(/^---[ \t]*\r?\n[\s\S]*?\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/, (m) => '\n'.repeat((m.match(/\n/g) || []).length));

  function safeDecode(value) {
    try { return decodeURIComponent(value); } catch { return value; }
  }
  const isRelative = (u) => u && !/^([a-z][a-z0-9+.-]*:|#|\/\/)/i.test(u);
  let baseHref = '';
  let blocks = [];
  let lastAnchorBlock = 0;
  let orderedBlockLines = true;
  let editable = false;

  function resolveURLs(root) {
    for (const [sel, attr] of [['img[src]', 'src'], ['a[href]', 'href'], ['video[src]', 'src'], ['audio[src]', 'src'], ['source[src]', 'src'], ['video[poster]', 'poster']]) {
      for (const el of root.querySelectorAll(sel)) {
        const v = el.getAttribute(attr);
        if (!isRelative(v) || (!baseHref && !v.startsWith('/'))) continue;
        try {
          const abs = new URL(v, baseHref || document.baseURI).href;
          el.setAttribute(`data-mp-${attr}`, v); // 保存时写回原始相对路径
          el.setAttribute(attr, abs);
        } catch (_) { /* 保留原值 */ }
      }
    }
  }

  // 旧版插图可能把文件名中的 # 或 ? 写成 URL 片段或查询。仅在本地图加载失败后重试。
  document.addEventListener('error', (event) => {
    const img = event.target;
    if (!(img instanceof HTMLImageElement) || !$content()?.contains(img)) return;
    if (!img.src.startsWith('file:') || !/[?#]/.test(img.src)) return;
    const original = img.getAttribute('data-mp-src') || img.getAttribute('src');
    const path = original.replace(/[?#]/g, encodeURIComponent);
    const retry = new URL(path, baseHref || document.baseURI);
    if (retry.protocol !== 'file:' || retry.href === img.src) return;
    img.setAttribute('data-mp-src', path);
    img.src = retry.href;
  }, true);

  let markdown = '';
  let renderRevision = 0;
  let editedSinceRender = false;
  let blank = false;
  let editTail = null;
  let taskBoxes = [];
  let renderedBlocks = [];
  let highlightPending = false;
  let pendingHighlight = null;
  function sameBlock(a, b) {
    return a.key === b.key && a.highlightReady === b.highlightReady;
  }
  function requestHighlight() {
    if (window.hljs || highlightPending) return;
    highlightPending = true;
    const script = document.createElement('script');
    script.src = 'highlight.min.js';
    script.onerror = () => { highlightPending = false; };
    script.onload = () => {
      highlightPending = false;
      quiet(() => {
        const anchor = getSelection()?.anchorNode;
        for (const pre of $content().querySelectorAll('.code-block pre')) {
          if (editable && pre.contains(anchor)) pendingHighlight = pre;
          else rehighlight(pre);
        }
        // 已原地高亮的块继续复用，光标所在块在离开或下次渲染时补齐。
        for (const block of renderedBlocks) {
          if (block.highlightReady === false && !block.el.contains(pendingHighlight)) block.highlightReady = true;
        }
      });
    };
    document.head.appendChild(script);
  }

  function crossesBlock(t) {
    const stack = [];
    for (const child of t.type === 'html_block' ? [t] : t.children || []) {
      if ((child.type !== 'html_inline' && child.type !== 'html_block') || child.meta?.taskCheckbox) continue;
      const raw = child.content.trim();
      if (/^<!--(?:(?!-->)[\s\S])*-->$/.test(raw) || /^<(?:br|hr|img)\b[^<>]*>$/i.test(raw)) continue;
      const pair = /^<(\/?)(kbd|sub|sup|mark|u|del)\s*>$/i.exec(raw);
      if (!pair) return true;
      const tag = pair[2].toLowerCase();
      if (pair[1]) { if (stack.pop() !== tag) return true; }
      else stack.push(tag);
    }
    return !!stack.length;
  }

  // 全文解析负责解析跨段引用和标题重名。比较最终 HTML，确保其他段落的编辑
  // 改变引用或标题 ID 时，相应 DOM 也能更新。
  function renderBlocks(root, text, canReuse) {
    const env = { editable: true };
    const tokens = md.parse(text, env);
    const renderTokens = (group) => md.renderer.render(group, md.options, env);
    // 原始 HTML 可以跨 Markdown 块闭合标签，必须作为一个 HTML 片段解析。
    const hasRawHTML = tokens.some(crossesBlock);
    if (hasRawHTML || blank) {
      root.innerHTML = blank ? '<p><br></p>' : renderTokens(tokens);
      resolveURLs(root);
      renderedBlocks = [];
      return;
    }
    const chunks = [];
    for (let i = 0; i < tokens.length;) {
      const start = i++;
      if (tokens[start].nesting === 1) {
        while (i < tokens.length && !(tokens[i].level === 0 && tokens[i].nesting === -1)) i++;
        if (i < tokens.length) i++;
      }
      const token = tokens[start];
      const body = tokens[start + 1];
      // Reuse only self-contained blocks. Reference links and heading IDs depend on other blocks.
      const cacheKey = token.type === 'paragraph_open' && i === start + 3 && body?.type === 'inline'
        && !body.content.includes('[') ? body.content : token.type === 'fence' ? token.content : null;
      const old = canReuse && cacheKey !== null && renderedBlocks[chunks.length];
      const mapping = cacheKey !== null ? JSON.stringify([token.type, token.attrs, token.info, token.type === 'fence' && !!window.hljs]) : null;
      if (old && old.cacheKey === cacheKey && old.mapping === mapping) {
        chunks.push(old);
        continue;
      }
      const html = renderTokens(tokens.slice(start, i));
      const line = tokens[start].map?.[0] ?? 0;
      const key = token.type === 'fence'
        ? JSON.stringify(['fence', token.content, token.info, token.attrGet('data-next') - line, token.attrGet('data-end') - line])
        : html.replace(/ data-(line|end|next)="(\d+)"/g, (_, name, value) => ` data-${name}="${value - line}"`);
      const highlightReady = token.type === 'fence' ? !!window.hljs : null;
      chunks.push({ html, key, line, cacheKey, mapping, highlightReady });
    }
    const previous = renderedBlocks;
    const reusable = canReuse && previous.length > 0 && previous.length === root.childElementCount;
    let prefix = 0;
    let suffix = 0;
    if (reusable) {
      const limit = Math.min(chunks.length, previous.length);
      while (prefix < limit && sameBlock(chunks[prefix], previous[prefix])) prefix++;
      while (suffix < limit - prefix && sameBlock(chunks[chunks.length - 1 - suffix], previous[previous.length - 1 - suffix])) suffix++;
    }
    if (!reusable || prefix + suffix < Math.max(chunks.length, previous.length)) {
      const replacement = document.createElement('template');
      replacement.innerHTML = chunks.slice(prefix, chunks.length - suffix).map((c) => c.html).join('');
      resolveURLs(replacement.content);
      if (prefix || suffix) {
        const first = root.children[prefix];
        const after = suffix ? previous[previous.length - suffix].el : null;
        const cut = document.createRange();
        if (first) cut.setStartBefore(first); else cut.setStart(root, root.childNodes.length);
        if (after) cut.setEndBefore(after); else cut.setEnd(root, root.childNodes.length);
        cut.deleteContents();
        root.insertBefore(replacement.content, after);
      } else {
        root.replaceChildren(replacement.content);
      }
    }
    // 内容相同、位置移动的块保留节点（包括图片与滚动容器），仅平移源码映射。
    renderedBlocks = chunks.map(({ line, key }, i) => {
      const el = root.children[i];
      const old = i < prefix ? previous[i] : i >= chunks.length - suffix ? previous[i + previous.length - chunks.length] : null;
      if (old && line !== old.line) {
        const delta = line - old.line;
        for (const node of [el, ...el.querySelectorAll('[data-line], [data-end], [data-next]')]) {
          for (const name of ['line', 'end', 'next']) {
            if (node.hasAttribute('data-' + name)) node.dataset[name] = String(Number(node.dataset[name]) + delta);
          }
        }
      }
      return { ...chunks[i], el };
    });
  }

  const outline = document.createElement('nav');
  outline.className = 'mp-outline';
  outline.hidden = true;
  let sections = [];
  function updateOutline() {
    if (outline.hidden) return;
    sections = Array.from($content().querySelectorAll('h1,h2,h3,h4,h5,h6'));
    outline.replaceChildren();
    for (const heading of sections) {
      const button = document.createElement('button');
      button.style.paddingLeft = (Number(heading.tagName[1]) * 10) + 'px';
      button.textContent = heading.textContent;
      button.onclick = () => heading.scrollIntoView({ behavior: 'smooth' });
      outline.append(button);
    }
    if (!sections.length) outline.textContent = '暂无标题';
    highlightSection();
  }
  function highlightSection() {
    if (!sections.length || outline.hidden) return;
    const i = Math.max(0, firstAfter(sections.length, n => sections[n].getBoundingClientRect().top > 42) - 1);
    const button = outline.children[i];
    if (!button || button.classList.contains('current')) return;
    outline.querySelector('.current')?.classList.remove('current');
    button.classList.add('current');
    outline.scrollTop = button.offsetTop - outline.clientHeight / 2;
  }
  function toggleOutline() {
    document.body.append(outline);
    outline.hidden = !outline.hidden;
    document.body.classList.toggle('with-outline', !outline.hidden);
    updateOutline();
  }
  let syncScroll = false, syncTimer = 0;
  window.addEventListener('wheel', () => {
    if (!syncScroll || !editable) return;
    clearTimeout(syncTimer);
    syncTimer = setTimeout(() => post({ type: 'scroll', line: anchorLine() }), 90);
  }, { passive: true });
  const lightbox = document.createElement('dialog');
  lightbox.className = 'mp-lightbox';
  lightbox.onclick = () => lightbox.close();
  document.addEventListener('click', e => {
    if (editable || !e.target.matches('img') || e.target.closest('a') || !$content().contains(e.target)) return;
    document.body.append(lightbox);
    lightbox.replaceChildren(e.target.cloneNode(false));
    lightbox.showModal();
  });
  function refreshImages() {
    for (const image of $content().querySelectorAll('img')) {
      if (!image.src.startsWith('file:')) continue;
      const url = new URL(image.src);
      if (!image.hasAttribute('data-mp-src')) image.dataset.mpSrc = image.getAttribute('src');
      url.searchParams.set('mpRefresh', Date.now());
      image.src = url.href;
    }
  }

  // Preview-only transformations are discarded before the document becomes editable.
  const scripts = new Map();
  let previewGeneration = 0;
  let enhanced = false;
  function loadScript(name) {
    if (!scripts.has(name)) scripts.set(name, new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = 'math/' + name;
      script.onload = resolve;
      script.onerror = error => {
        scripts.delete(name);
        script.remove();
        reject(error);
      };
      document.head.appendChild(script);
    }));
    return scripts.get(name);
  }

  async function enhancePreview() {
    const generation = ++previewGeneration;
    const stale = () => generation !== previewGeneration || editable;
    const root = $content();
    if (editable) return;
    const diagrams = Array.from(root.querySelectorAll('.code-block')).filter(el =>
      el.querySelector('.code-lang')?.textContent === 'mermaid');
    // 单美元符号内侧不允许空白，结束符不能紧跟数字（如 $10 到 $20）。
    const math = /(?<![\\$])(?:\$\$([\s\S]+?)\$\$|\$(?![\s$])([^$\n]*?[^\s$])\$(?![\d$]))/g;
    if (markdown.search(math) !== -1) {
      if (!document.querySelector('link[href="math/katex.min.css"]')) {
        const link = document.createElement('link');
        link.rel = 'stylesheet';
        link.href = 'math/katex.min.css';
        document.head.appendChild(link);
      }
      await loadScript('katex.min.js');
      if (stale()) return;
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
      const nodes = [];
      while (walker.nextNode()) {
        const node = walker.currentNode;
        if (node.data.includes('$') && !node.parentElement.closest('pre,code,script,style,textarea,option,noscript,.katex'))
          nodes.push(node);
      }
      for (const node of nodes) {
        const fragment = document.createDocumentFragment();
        let start = 0;
        for (const match of node.data.matchAll(math)) {
          const span = document.createElement('span');
          katex.render(match[1] ?? match[2], span, {
            displayMode: match[1] !== undefined, throwOnError: false, trust: false, maxSize: 20, maxExpand: 500
          });
          fragment.append(node.data.slice(start, match.index), span);
          start = match.index + match[0].length;
        }
        if (start) {
          enhanced = true;
          fragment.append(node.data.slice(start));
          node.replaceWith(fragment);
        }
      }
    }
    if (diagrams.length) {
      await loadScript('mermaid.min.js');
      if (stale()) return;
      mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', maxTextSize: 50000, suppressErrorRendering: true });
      for (const [i, element] of diagrams.entries()) {
        const code = element.querySelector('pre code')?.textContent || '';
        if (!code || code.length > 50000 || /%%\{|^\s*---/.test(code)) continue;
        try {
          const { svg } = await mermaid.render('mpDiagram' + generation + '_' + i, code);
          if (stale()) return;
          enhanced = true;
          const graphic = document.createElement('div');
          graphic.innerHTML = svg;
          graphic.querySelectorAll('script, foreignObject script, image, a').forEach(node => node.remove());
          element.replaceChildren(graphic);
        } catch { /* Keep source for unsupported or invalid diagrams. */ }
      }
    }
    if (!stale() && enhanced) {
      find.index = null;
      if (find.q) runFind(find.q, true, false);
    }
  }

  function render(src, base, edit, revision) {
    const canReuse = !enhanced && !editedSinceRender && !observer?.takeRecords().length && baseHref === (base || '');
    stopObserving();
    baseHref = base || '';
    markdown = String(src || '');
    if (renderRevision !== revision) {
      editSequence = 0;
      undoStack.length = redoStack.length = 0;
    }
    renderRevision = revision;
    editedSinceRender = false;
    source = null;
    editTail?.remove();
    editTail = null;
    const text = stripFrontMatter(markdown);
    blank = !text.trim();
    const root = $content();
    resetSearchPaint();
    find.index = null;
    renderBlocks(root, text, canReuse);
    blocks = Array.from(root.querySelectorAll('[data-line]'), (el) => ({ el, line: Number(el.dataset.line) }));
    lastAnchorBlock = 0;
    orderedBlockLines = blocks.every((b, i) => !i || b.line >= blocks[i - 1].line);
    taskBoxes = root.querySelectorAll('.task-item input[type="checkbox"]');
    enhanced = false;
    applyMode(!!edit);
    enhancePreview().catch(() => {});
    updateOutline();
    restoreAnchor();
    if (find.q) runFind(find.q, true, false);
    return findInfo();
  }

  function setMode(edit) {
    if (editable === edit) return;
    if (observer) {
      flushEdits();
      stopObserving();
    }
    // 实际编辑后重建源码行映射，单纯切换模式则复用已高亮的 DOM。
    const rebuilt = enhanced || editedSinceRender;
    if (rebuilt) {
      render(markdown, baseHref, edit, renderRevision);
    } else {
      applyMode(edit);
      enhancePreview().catch(() => {});
    }
    return { rebuilt, ...findInfo() };
  }

  function firstAfter(count, isAfter) {
    let lo = 0;
    let hi = count;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (isAfter(mid)) hi = mid; else lo = mid + 1;
    }
    return lo;
  }

  function scrollToLine(line, atEnd) {
    if (atEnd) { window.scrollTo(0, document.documentElement.scrollHeight); return; }
    const nextIndex = orderedBlockLines ? firstAfter(blocks.length, (i) => blocks[i].line > line) :
      blocks.findIndex((b) => b.line > line);
    const i = nextIndex < 0 ? blocks.length : nextIndex;
    const prev = blocks[i - 1];
    const next = blocks[i];
    if (!prev) { window.scrollTo(0, 0); return; }
    const top = (el) => el.getBoundingClientRect().top + window.scrollY;
    let y = top(prev.el);
    if (next && next.line > prev.line) {
      const ny = top(next.el);
      if (ny > y) y += (ny - y) * ((line - prev.line) / (next.line - prev.line));
    }
    window.scrollTo(0, Math.max(0, y - 28));
  }

  document.addEventListener('mouseover', (event) => {
    const label = event.target.closest('.code-lang');
    if (label) label.title = editable ? '更改代码块语言' : '';
  });

  // 交互：代码块复制、页内锚点
  document.addEventListener('click', (e) => {
    const btn = e.target.closest('.code-copy');
    if (btn) {
      const code = btn.parentElement.querySelector('pre code');
      post({ type: 'copyText', text: code ? code.textContent : '' });
      btn.classList.add('copied');
      setTimeout(() => btn.classList.remove('copied'), 1200);
      return;
    }
    if (editable) { onEditClick(e); return; }
    const a = e.target.closest('a[href^="#"]');
    if (a) {
      e.preventDefault();
      const id = safeDecode(a.getAttribute('href').slice(1));
      const target = id ? document.getElementById(id) || document.getElementsByName(id)[0] : null;
      if (target) target.scrollIntoView({ behavior: 'smooth', block: 'start' });
      else if (!id) window.scrollTo({ top: 0, behavior: 'smooth' });
    }
  });

  // 所见即所得中按住 ⌘ 时链接可点击打开：标记 mp-meta 让链接显示手型光标
  const setMeta = (on) => { if (document.body.classList.contains('mp-meta') !== on) document.body.classList.toggle('mp-meta', on); };
  document.addEventListener('keydown', (e) => editable && setMeta(e.metaKey));
  document.addEventListener('keyup', (e) => editable && setMeta(e.metaKey));
  document.addEventListener('mousemove', (e) => editable && setMeta(e.metaKey));
  window.addEventListener('blur', () => setMeta(false));

  // ---------- 查找：在渲染结果中高亮全部匹配，当前项另色 ----------
  const FIND_PAINT_LIMIT = 5000;
  const find = { q: '', offsets: [], cur: -1, index: null, visibility: null, refresh: 0, repaint: null,
    paintFrame: 0, legacyStart: 0, legacyMarks: [] };
  const hitCount = () => find.offsets.length / 2;
  const customHighlights = !!(window.CSS?.highlights && window.Highlight && window.IntersectionObserver);
  const FIND_SKIP = '.code-copy, .code-lang, style, script';
  const FIND_BLOCK = 'p, li, h1, h2, h3, h4, h5, h6, pre, td, th, blockquote, dt, dd, figcaption, div, table, ul, ol';

  // 文本节点按文档顺序拼成一个字符串，块之间插入分隔符，避免跨段落匹配
  function textIndex() {
    if (find.index) return find.index;
    const nodes = [];
    let str = '';
    let lastBlock = null;
    const walker = document.createTreeWalker($content(), NodeFilter.SHOW_TEXT, {
      acceptNode: (n) => (!n.data || n.parentElement.closest(FIND_SKIP) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT),
    });
    for (let n = walker.nextNode(); n; n = walker.nextNode()) {
      const block = n.parentElement.closest(FIND_BLOCK);
      if (block !== lastBlock) {
        if (str) str += '\u0000';
        lastBlock = block;
      }
      nodes.push({ node: n, block: block || n.parentElement, start: str.length, len: n.data.length });
      str += n.data;
    }
    find.index = { str, nodes };
    return find.index;
  }

  function clearMarks() {
    const marks = $content().querySelectorAll('mark.mp-find');
    if (!marks.length) return;
    const parents = new Set();
    for (const m of marks) {
      parents.add(m.parentNode);
      m.replaceWith(...m.childNodes);
    }
    for (const p of parents) p.normalize();
  }

  function wrapText(node, a, b) {
    let n = node;
    if (b < n.data.length) n.splitText(b);
    if (a > 0) n = n.splitText(a);
    const mark = document.createElement('mark');
    mark.className = 'mp-find';
    n.parentNode.insertBefore(mark, n);
    mark.appendChild(n);
    return mark;
  }

  function resetSearchPaint() {
    cancelAnimationFrame(find.refresh);
    cancelAnimationFrame(find.paintFrame);
    find.refresh = 0;
    find.paintFrame = 0;
    find.repaint = null;
    find.visibility?.disconnect();
    find.visibility = null;
    if (customHighlights) {
      CSS.highlights.delete('mp-find');
      CSS.highlights.delete('mp-current');
    } else {
      clearLegacyPaint();
    }
  }

  function invalidateFindIndex() {
    find.index = null;
    if (!find.q || find.refresh) return;
    find.refresh = requestAnimationFrame(refreshFind);
  }

  function refreshFind() {
    if (!find.q || find.index) return;
    const info = runFind(find.q, true, false);
    post({ type: 'findChanged', ...info });
  }

  // 计数与导航只存 UTF-16 起止偏移。DOM Range 按需生成。
  function hitAt(i) {
    const { nodes } = textIndex();
    const start = find.offsets[i * 2];
    const end = find.offsets[i * 2 + 1];
    const after = (offset) => {
      let lo = 0, hi = nodes.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (nodes[mid].start + nodes[mid].len <= offset) lo = mid + 1;
        else hi = mid;
      }
      return nodes[lo];
    };
    return { start, end, a: after(start), b: after(end - 1) };
  }

  function hitRange(hit) {
    const range = document.createRange();
    range.setStart(hit.a.node, hit.start - hit.a.start);
    range.setEnd(hit.b.node, hit.end - hit.b.start);
    return range;
  }

  function observeSearchGroups(groups) {
    const byBlock = new Map();
    for (const group of groups) {
      if (!byBlock.has(group.block)) byBlock.set(group.block, []);
      byBlock.get(group.block).push(group);
    }
    const visible = new Set();
    function paint() {
      if (find.visibility !== observer || !find.index) return;
      const ranges = [];
      function collect(start, end) {
        if (ranges.length >= FIND_PAINT_LIMIT) return;
        if (end - start > 32) {
          // 同一超长段落或代码块可包含数千项；用涵盖整段匹配的 Range
          // 剔除屏外的一半。折行、RTL、行内元素也包含在该矩形中。
          const span = hitRange(hitAt(start));
          const last = hitAt(end - 1);
          span.setEnd(last.b.node, last.end - last.b.start);
          const box = span.getBoundingClientRect();
          if (box.bottom < -100 || box.top > innerHeight + 100) return;
          if (box.top < -100 || box.bottom > innerHeight + 100) {
            const mid = (start + end) >>> 1;
            collect(start, mid);
            collect(mid, end);
            return;
          }
        }
        for (let i = start; i < end && ranges.length < FIND_PAINT_LIMIT; i++) ranges.push(hitRange(hitAt(i)));
      }
      for (const el of visible) for (const group of byBlock.get(el)) collect(group.start, group.end);
      CSS.highlights.set('mp-find', new Highlight(...ranges));
      const current = CSS.highlights.get('mp-current');
      if (current) {
        CSS.highlights.delete('mp-current');
        CSS.highlights.set('mp-current', current);
      }
    }
    const observer = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        if (entry.isIntersecting) visible.add(entry.target);
        else visible.delete(entry.target);
      }
      paint();
    }, { rootMargin: '100px 0px' });
    find.visibility = observer;
    for (const el of byBlock.keys()) observer.observe(el);
    if (groups.some((group) => group.end - group.start > 32)) find.repaint = paint;
  }

  function scheduleFindPaint() {
    if (!find.repaint || find.paintFrame) return;
    find.paintFrame = requestAnimationFrame(() => {
      find.paintFrame = 0;
      find.repaint?.();
    });
  }
  window.addEventListener('scroll', scheduleFindPaint, { passive: true, capture: true });
  window.addEventListener('resize', scheduleFindPaint);

  function clearLegacyPaint() {
    if (!find.legacyMarks.length) return;
    quiet(clearMarks);
    find.legacyMarks = [];
    find.index = null; // 旧版高亮拆分、合并了真实文本节点
  }

  // 旧 WebKit 只为当前批次添加 DOM 标记。跨批次时按需恢复原节点并更新。
  function paintLegacyHits(index) {
    clearLegacyPaint();
    const start = Math.floor(index / FIND_PAINT_LIMIT) * FIND_PAINT_LIMIT;
    const end = Math.min(start + FIND_PAINT_LIMIT, hitCount());
    const { nodes } = textIndex();
    find.legacyStart = start;
    quiet(() => {
      let i = nodes.length - 1;
      for (let h = end - 1; h >= start; h--) {
        const from = find.offsets[h * 2];
        const to = find.offsets[h * 2 + 1];
        while (nodes[i].start >= to) i--;
        const marks = [];
        for (let j = i; j >= 0 && nodes[j].start + nodes[j].len > from; j--) {
          const nd = nodes[j];
          marks.unshift(wrapText(nd.node, Math.max(from - nd.start, 0), Math.min(to - nd.start, nd.len)));
        }
        find.legacyMarks[h - start] = marks;
      }
    });
  }

  function runFind(q, keep, scroll) {
    const pending = observer?.takeRecords();
    if (pending?.length) onMutations(pending);
    const prev = find.cur;
    resetSearchPaint();
    find.q = q || '';
    find.offsets = [];
    find.cur = -1;
    if (!find.q) return findInfo();
    const { str, nodes } = textIndex();
    const re = new RegExp(find.q.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'giu');
    const groups = [];
    let i = 0;
    for (let m = re.exec(str); m; m = re.exec(str)) {
      const start = m.index;
      const end = start + m[0].length;
      while (i < nodes.length && nodes[i].start + nodes[i].len <= start) i++;
      if (!nodes[i] || nodes[i].start > start) continue;
      const a = nodes[i];
      while (i + 1 < nodes.length && nodes[i + 1].start < end) i++;
      const b = nodes[i];
      if (a.block !== b.block || end > b.start + b.len) continue;
      const index = hitCount();
      find.offsets.push(start, end);
      const group = groups[groups.length - 1];
      if (group?.block === a.block) group.end++;
      else groups.push({ block: a.block, start: index, end: index + 1 });
      if (index >= 5000) break;
    }
    if (!hitCount()) return findInfo();
    if (customHighlights) observeSearchGroups(groups);
    let idx = 0;
    if (keep && prev >= 0) {
      idx = Math.min(prev, hitCount() - 1);
    } else if (window.scrollY > 0) {
      for (const group of groups) {
        if (group.block.getBoundingClientRect().bottom < 0) continue;
        let first = group.start;
        while (first < group.end && hitRange(hitAt(first)).getBoundingClientRect().bottom < 0) first++;
        if (first < group.end) {
          idx = first;
          break;
        }
      }
    }
    setCurrent(idx, scroll);
    return findInfo();
  }

  function setCurrent(i, scroll) {
    const prev = find.cur;
    find.cur = i;
    if (!customHighlights) {
      if (!find.legacyMarks[i - find.legacyStart]) paintLegacyHits(i);
      find.legacyMarks[prev - find.legacyStart]?.forEach((m) => m.classList.remove('current'));
      const marks = find.legacyMarks[i - find.legacyStart];
      marks.forEach((m) => m.classList.add('current'));
      if (scroll) {
        const rect = marks[0].getBoundingClientRect();
        if (rect.top < 64 || rect.bottom > window.innerHeight - 24 || rect.left < 0 || rect.right > window.innerWidth)
          marks[0].scrollIntoView({ block: 'center', inline: 'nearest' });
      }
      return;
    }
    const hit = hitAt(i);
    const range = hitRange(hit);
    const paint = new Highlight(range);
    // 部分 WebKit 版本按注册顺序决定重叠颜色，当前项亦最后注册。
    paint.priority = 1;
    CSS.highlights.delete('mp-current');
    CSS.highlights.set('mp-current', paint);
    if (scroll) {
      const rect = () => range.getClientRects()[0] || range.getBoundingClientRect();
      const pane = hit.a.node.parentElement.closest('pre, .table-wrap');
      if (pane && pane.scrollWidth > pane.clientWidth) {
        const box = pane.getBoundingClientRect();
        const r = rect();
        if (r.left < box.left) pane.scrollLeft += r.left - box.left;
        else if (r.right > box.right) pane.scrollLeft += r.right - box.right;
      }
      const r = rect();
      if (r.top < 64 || r.bottom > window.innerHeight - 24) window.scrollBy(0, r.top - (window.innerHeight - r.height) / 2);
    }
  }

  function stepFind(delta) {
    if (find.refresh) refreshFind();
    if (hitCount()) setCurrent((find.cur + delta + hitCount()) % hitCount(), true);
    return findInfo();
  }

  function findInfo() {
    return { count: hitCount(), index: find.cur + 1, query: find.q };
  }

  function closeFind(select) {
    if (find.refresh) refreshFind();
    resetSearchPaint();
    if (select && find.cur >= 0) {
      const range = hitRange(hitAt(find.cur));
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(range);
    }
    find.q = '';
    find.offsets = [];
    find.cur = -1;
    find.index = null;
  }

  // ---------- 所见即所得：直接编辑渲染结果，按 Markdown 写回 ----------
  // 只支持 Markdown 能表达的格式；未改动的顶层块原样写回源码，只有改过的块重新生成 Markdown。
  let source = null;
  let dirty = new WeakSet();
  let originalImageBlocks = new WeakMap();
  let editSequence = 0;
  let pendingBlock = null;
  let changedStructure = false;
  let lastEditedBlock = null;
  let observer = null;
  let emitTimer = 0;
  let codeLangTarget = null;
  let savedRange = null;
  let imageRange = null;
  let activePre = null;
  const ctx = { table: false, paste: false };
  const exec = (cmd, value) => document.execCommand(cmd, false, value);
  // 查找高亮等界面改动不算编辑
  const quiet = (fn) => {
    const pending = observer?.takeRecords();
    if (pending?.length) onMutations(pending);
    const r = fn();
    if (observer) observer.takeRecords();
    return r;
  };

  function topOf(node) {
    const root = $content();
    let n = node;
    while (n && n.parentNode !== root) n = n.parentNode;
    return n || null;
  }

  function selClosest(selector) {
    const sel = window.getSelection();
    if (!sel || !sel.rangeCount) return null;
    const n = sel.anchorNode;
    const el = n && (n.nodeType === 1 ? n : n.parentElement);
    const hit = el && el.closest(selector);
    return hit && $content().contains(hit) ? hit : null;
  }

  function caretAt(el, atEnd) {
    const r = document.createRange();
    r.selectNodeContents(el);
    r.collapse(!atEnd);
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(r);
  }

  const emptyP = () => {
    const p = document.createElement('p');
    p.appendChild(document.createElement('br'));
    return p;
  };

  function stopObserving() {
    if (observer) {
      observer.disconnect();
      observer = null;
    }
    clearTimeout(emitTimer);
    emitTimer = 0;
    activePre = null;
    pendingHighlight = null;
    if (composing) post({ type: 'composition', active: false });
    composing = false;
    imageRange = null;
    hideToolbar();
  }

  function applyMode(edit) {
    editable = edit;
    const root = $content();
    document.body.classList.toggle('mp-editing', edit);
    if (edit) scheduleThumb();
    const hint = $hint();
    hint.textContent = edit ? '直接在这里书写…' : '空白文档 · 切换到「编辑」开始书写';
    hint.hidden = !blank;
    for (const box of taskBoxes) box.disabled = !edit;
    if (!edit) {
      root.removeAttribute('contenteditable');
      if (editTail) editTail.remove();
      editTail = null;
      return;
    }
    root.setAttribute('contenteditable', 'true');
    root.setAttribute('spellcheck', 'false');
    exec('defaultParagraphSeparator', 'p');
    exec('styleWithCSS', false);
    if (!source) {
      const lines = markdown.split('\n');
      let firstLine = lines.length;
      for (const el of root.querySelectorAll('[data-next]')) firstLine = Math.min(firstLine, Number(el.dataset.line));
      const prefix = lines.slice(0, firstLine);
      while (prefix.length && !prefix[prefix.length - 1].trim()) prefix.pop();
      source = { lines, prefix, trailingNewline: !markdown || markdown.endsWith('\n') };
      dirty = new WeakSet();
      originalImageBlocks = new WeakMap();
      lastEditedBlock = null;
      pendingBlock = null;
      changedStructure = false;
      for (const el of root.querySelectorAll('span, font')) if (!el.closest('pre')) el.setAttribute('data-mp-keep', '');
    }
    const last = root.lastElementChild;
    if (!last || !/^(P|H[1-6])$/.test(last.tagName)) {
      editTail = emptyP();
      root.appendChild(editTail);
    }
    observer = new MutationObserver(onMutations);
    observer.observe(root, { subtree: true, childList: true, characterData: true, attributes: true, attributeFilter: ['checked'] });
    lastState = '';
    reportState();
  }

  // WebKit 清空编辑区后可能保留一个段落或一个换行。文字、图片及其他块都属于正文。
  function updateEditingHint() {
    const root = $content();
    const block = root.firstChild;
    const line = block?.nodeName === 'P' || block?.nodeName === 'DIV' ? block : root;
    const child = line.firstChild;
    const empty = block === root.lastChild && (!child || (child === line.lastChild &&
      (child.nodeName === 'BR' || (child.nodeType === Node.TEXT_NODE && child.data === ''))));
    $hint().hidden = composing || !empty;
  }

  let composing = false;
  document.addEventListener('compositionstart', (event) => {
    if (!editable || !$content().contains(event.target)) return;
    composing = true;
    post({ type: 'composition', active: true });
    $hint().hidden = true;
  });
  document.addEventListener('compositionend', () => {
    if (!composing) return;
    composing = false;
    post({ type: 'composition', active: false });
    if (editable) updateEditingHint();
  });

  function onMutations(records) {
    invalidateFindIndex();
    const root = $content();
    for (const r of records) {
      if (r.target === root) {
        changedStructure = true;
        r.addedNodes.forEach((n) => dirty.add(n));
        continue;
      }
      const top = topOf(r.target);
      if (top) {
        dirty.add(top);
        if (pendingBlock && pendingBlock !== top) changedStructure = true;
        pendingBlock = top;
      } else {
        changedStructure = true;
      }
    }
    updateEditingHint();
    editedSinceRender = true;
    scheduleEmit();
  }

  function scheduleEmit() {
    clearTimeout(emitTimer);
    emitTimer = setTimeout(emit, 80);
  }

  function flushEdits() {
    const pending = observer?.takeRecords();
    if (pending?.length) onMutations(pending);
    if (emitTimer) {
      clearTimeout(emitTimer);
      emit();
    }
  }

  document.addEventListener('focusout', (event) => {
    if (editable && $content().contains(event.target) && !$content().contains(event.relatedTarget)) flushEdits();
  });

  const undoStack = [], redoStack = [];
  function replay(back) {
    if (!editable || composing) return;
    flushEdits();
    const entry = (back ? undoStack : redoStack).pop();
    if (!entry) return;
    (back ? redoStack : undoStack).push(entry);
    const { offset, removed, inserted } = entry;
    const length = (back ? inserted : removed).length;
    const replacement = back ? removed : inserted;
    const baseLength = markdown.length;
    const next = markdown.slice(0, offset) + replacement + markdown.slice(offset + length);
    render(next, baseHref, true, renderRevision);
    post({ type: 'edited', revision: renderRevision, sequence: ++editSequence, baseLength, offset, length, replacement });
    const line = next.slice(0, offset + replacement.length).split('\n').length - 1;
    const block = [...$content().children].reverse().find(el => Number(el.dataset.line) <= line) || $content().firstElementChild;
    if (block) {
      const range = document.createRange();
      range.selectNodeContents(block);
      range.collapse(false);
      getSelection().removeAllRanges();
      getSelection().addRange(range);
    }
    reportState();
  }
  function emit() {
    emitTimer = 0;
    const block = changedStructure ? null : pendingBlock;
    pendingBlock = null;
    changedStructure = false;
    let offset = 0;
    let before = markdown;
    const baseLength = markdown.length;
    let after;
    // 连续编辑同一个非空块时，外围空行和相邻原始块的拼接方式已经确定。
    if (block && lastEditedBlock?.el === block && block.parentNode === $content() && !originalImageBlocks.has(block)) {
      const lines = blockMd(block).split('\n');
      while (lines.length && !lines[lines.length - 1].trim()) lines.pop();
      if (lines.length) {
        offset = lastEditedBlock.offset;
        before = lastEditedBlock.text;
        after = lines.join('\n');
        lastEditedBlock.text = after;
      }
    }
    const fullDocument = after === undefined;
    if (fullDocument) {
      lastEditedBlock = null;
      after = serializeDoc(block);
    }
    if (before === after) return;
    const patch = textChange(before, after);
    patch.offset += offset;
    updateOutline();
    undoStack.push({ offset: patch.offset, removed: markdown.slice(patch.offset, patch.offset + patch.length),
      inserted: patch.replacement });
    if (undoStack.length > 100) undoStack.shift();
    redoStack.length = 0;
    reportState();
    markdown = fullDocument ? after :
      markdown.slice(0, patch.offset) + patch.replacement + markdown.slice(patch.offset + patch.length);
    post({ type: 'edited', revision: renderRevision, sequence: ++editSequence, baseLength, ...patch });
  }

  // JS 与 NSString 都以 UTF-16 计数，传递的字符串边界必须保留完整的代理对。
  function textChange(before, after) {
    let start = 0;
    const common = Math.min(before.length, after.length);
    while (start < common && before.charCodeAt(start) === after.charCodeAt(start)) start++;
    let tail = 0;
    while (tail < common - start && before.charCodeAt(before.length - 1 - tail) === after.charCodeAt(after.length - 1 - tail)) tail++;
    const low = (n) => n >= 0xdc00 && n <= 0xdfff;
    if (start && low(before.charCodeAt(start))) start--;
    if (tail && low(before.charCodeAt(before.length - tail))) tail--;
    return { offset: start, length: before.length - start - tail, replacement: after.slice(start, after.length - tail) };
  }

  // ----- DOM → Markdown -----
  const BLOCK_TAGS = new Set(['P', 'DIV', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'UL', 'OL', 'LI', 'BLOCKQUOTE', 'PRE', 'TABLE',
    'HR', 'SECTION', 'ARTICLE', 'HEADER', 'FOOTER', 'FIGURE', 'DL', 'DETAILS', 'ASIDE', 'NAV', 'MAIN']);
  const SKIP_TAGS = new Set(['STYLE', 'SCRIPT', 'META', 'TITLE', 'LINK', 'HEAD', 'TEMPLATE', 'BUTTON']);

  function infoOf(el, used) {
    if (el.nodeType !== 1 || dirty.has(el)) return null;
    const src = el.hasAttribute('data-next') ? el : el.querySelector(':scope > [data-next]');
    if (!src) return null;
    const start = Number(src.dataset.line);
    if (used.has(start)) return null; // 被拆分出来的副本
    used.add(start);
    return { start, end: Number(src.dataset.end), next: Number(src.dataset.next) };
  }

  function serializeDoc(track) {
    const used = new Set();
    const parts = blockUnits($content()).map((unit) => {
      let text;
      if (originalImageBlocks.has(unit.el) && dirty.has(unit.el)) {
        text = unitMd(unit);
        if (text === originalImageBlocks.get(unit.el)) dirty.delete(unit.el);
      }
      const info = unit.el ? infoOf(unit.el, used) : null;
      return { el: unit.el, info, text: info ? '' : (text ?? unitMd(unit)) };
    });
    const out = source.prefix.slice();
    if (out.length) out.push('');
    let offset = 0;
    const append = (lines) => {
      for (const line of lines) out.push(line);
    };
    for (let i = 0; i < parts.length; i++) {
      const p = parts[i];
      const n = parts[i + 1];
      if (p.info && n && n.info && n.info.start === p.info.next) {
        append(source.lines.slice(p.info.start, p.info.next));
        continue;
      }
      const body = p.info ? source.lines.slice(p.info.start, p.info.end) : (p.text ? p.text.split('\n') : []);
      while (body.length && !body[body.length - 1].trim()) body.pop();
      if (!body.length) continue;
      if (track && track === p.el && !p.info && !originalImageBlocks.has(track)) {
        for (const line of out) offset += line.length + 1;
        lastEditedBlock = { el: track, offset, text: body.join('\n') };
      }
      append(body);
      out.push('');
    }
    while (out.length && !out[out.length - 1].trim()) out.pop();
    return out.join('\n') + (out.length && source.trailingNewline ? '\n' : '');
  }

  // 子节点分组：块元素各成一组，连续的行内节点合成一个段落
  function blockUnits(container) {
    const units = [];
    let run = [];
    const flush = () => {
      if (run.some((n) => n.nodeType === 1 || n.data.trim())) units.push({ inline: run });
      run = [];
    };
    for (const n of container.childNodes) {
      if (n.nodeType === 1 && BLOCK_TAGS.has(n.tagName)) {
        flush();
        units.push({ el: n });
      } else if (n.nodeType === 1 || n.nodeType === 3) {
        run.push(n);
      }
    }
    flush();
    return units;
  }

  const unitMd = (unit) => (unit.el ? blockMd(unit.el) : paragraphMd(unit.inline));
  const blocksMd = (container, sep = '\n\n') => blockUnits(container).map(unitMd).filter((s) => s.trim()).join(sep);

  function blockMd(el) {
    const tag = el.tagName;
    if (/^H[1-6]$/.test(tag)) {
      const text = inlineMd(el).replace(/\\?\s*\n\s*/g, ' ').trim().replace(/(\s)(#+)$/, '$1\\$2');
      return text ? `${'#'.repeat(Number(tag[1]))} ${text}` : '';
    }
    switch (tag) {
      case 'P': return blockUnits(el).some((u) => u.el) ? blocksMd(el) : paragraphMd(el.childNodes);
      case 'PRE': return codeMd(el, el.dataset.lang || '');
      case 'UL': case 'OL': return listMd(el);
      case 'LI': return liMd(el, '- ', false).text;
      case 'BLOCKQUOTE': {
        const inner = blocksMd(el);
        return inner ? inner.split('\n').map((l) => (l ? `> ${l}` : '>')).join('\n') : '';
      }
      case 'HR': return '---';
      case 'TABLE': return tableMd(el);
      case 'DIV':
        if (el.classList.contains('code-block')) {
          const pre = el.querySelector('pre');
          const label = el.querySelector('.code-lang');
          return pre ? codeMd(pre, label ? label.textContent.trim() : '') : '';
        }
        if (el.classList.contains('table-wrap')) {
          const table = el.querySelector('table');
          return table ? tableMd(table) : '';
        }
        if (el.classList.contains('mp-raw')) return (el.dataset.raw || '').replace(/\n+$/, '');
      // falls through
      default:
        return blockUnits(el).some((u) => u.el) ? blocksMd(el) : paragraphMd(el.childNodes);
    }
  }

  function paragraphMd(nodes) {
    const text = Array.from(nodes).map(inl).join('');
    return escapeLineStarts(text).trim();
  }

  const inlineMd = (el) => Array.from(el.childNodes).map(inl).join('');

  function inl(n) {
    if (n.nodeType === 3) return escapeText(n.data);
    if (n.nodeType !== 1 || SKIP_TAGS.has(n.tagName)) return '';
    switch (n.tagName) {
      case 'BR': return isTrailingBr(n) ? '' : (ctx.table ? '<br>' : '\\\n');
      case 'STRONG': case 'B': return wrapMd(n, '**');
      case 'EM': case 'I': return wrapMd(n, '*');
      case 'DEL': case 'S': case 'STRIKE': return wrapMd(n, '~~');
      case 'CODE': return codeSpan(n.textContent);
      case 'A': return linkMd(n);
      case 'IMG': return imageMd(n);
      case 'INPUT': return '';
      case 'MARK':
        if (n.classList.contains('mp-find')) return inlineMd(n);
        break;
      case 'SPAN': case 'FONT':
        if (!n.hasAttribute('data-mp-keep')) return inlineMd(n);
        break;
      default:
        if (BLOCK_TAGS.has(n.tagName)) return inlineMd(n);
    }
    return ctx.paste ? inlineMd(n) : rawTag(n);
  }

  function isTrailingBr(br) {
    let n = br.nextSibling;
    while (n && n.nodeType === 3 && !n.data.trim()) n = n.nextSibling;
    return !n;
  }

  function rawTag(el) {
    const name = el.tagName.toLowerCase();
    const attrs = Array.from(el.attributes)
      .filter((a) => !/^(data-mp-|data-line|data-end|data-next|contenteditable$|spellcheck$)/.test(a.name))
      .map((a) => ` ${a.name}="${escapeHtml(el.getAttribute(`data-mp-${a.name}`) || a.value)}"`).join('');
    if (/^(img|br|hr|input|wbr)$/.test(name)) return `<${name}${attrs}>`;
    return `<${name}${attrs}>${inlineMd(el)}</${name}>`;
  }

  function wrapMd(el, mark) {
    const inner = inlineMd(el);
    if (!inner.trim()) return inner;
    const m = /^(\s*)([\s\S]*?)(\s*)$/.exec(inner);
    return `${m[1]}${mark}${m[2]}${mark}${m[3]}`;
  }

  function codeSpan(text) {
    const t = text.replace(/ /g, ' ').replace(/\n/g, ' ');
    if (!t) return '';
    const longest = Math.max(0, ...(t.match(/`+/g) || []).map((r) => r.length));
    const fence = '`'.repeat(longest + 1);
    const pad = /^`|`$/.test(t) || (/^ /.test(t) && / $/.test(t) && t.trim()) ? ' ' : '';
    const body = ctx.table ? t.replace(/\|/g, '\\|') : t;
    return `${fence}${pad}${body}${pad}${fence}`;
  }

  const destMd = (u) => (/[\s<>()]/.test(u) ? `<${u.replace(/[<>]/g, encodeURIComponent)}>` : u);
  const titleMd = (el) => {
    const t = el.getAttribute('title');
    return t ? ` "${t.replace(/"/g, '\\"')}"` : '';
  };

  function linkMd(a) {
    const href = a.getAttribute('data-mp-href') || a.getAttribute('href') || '';
    const text = a.textContent;
    // 自动识别的网址原样输出
    if (href && !a.querySelector('*') && (text === href || `http://${text}` === href || `mailto:${text}` === href)) return text;
    return `[${inlineMd(a)}](${destMd(href)}${titleMd(a)})`;
  }

  function imageMd(img) {
    const extra = Array.from(img.attributes).some((a) => !/^(src|alt|title|data-mp-.*)$/.test(a.name));
    if (extra && !ctx.paste) return rawTag(img);
    const src = img.getAttribute('data-mp-src') || img.getAttribute('src') || '';
    const alt = (img.getAttribute('alt') || '').replace(/[[\]\\|&*_`~<>!\x00-\x1f]/g, (c) => `&#${c.charCodeAt(0)};`);
    return `![${alt}](${destMd(src)}${titleMd(img)})`;
  }

  function escapeText(s) {
    let t = s.replace(/ /g, ' ')
      .replace(/[\\`*[\]<~]/g, '\\$&')
      .replace(/_/g, (m, i, str) => (/[\p{L}\p{N}]/u.test(str[i - 1] || '') && /[\p{L}\p{N}]/u.test(str[i + 1] || '') ? '_' : '\\_'))
      .replace(/&(?=#?[a-z0-9]+;)/gi, '&amp;');
    if (ctx.table) t = t.replace(/\|/g, '\\|');
    return t;
  }

  // 行首可能被误认为块语法的字符转义
  function escapeLineStarts(s) {
    return s.split('\n').map((line) => {
      const t = line.trim();
      if (/^(#{1,6}(\s|$)|>|[-+](\s|$)|=+$|-+$)/.test(t)) return `\\${t}`;
      return t.replace(/^(\d{1,9})([.)])(\s|$)/, '$1\\$2$3');
    }).join('\n');
  }

  function codeText(pre) {
    let s = '';
    const walk = (node) => {
      for (const c of node.childNodes) {
        if (c.nodeType === 3) s += c.data;
        else if (c.nodeType === 1) {
          if (c.tagName === 'BR') s += '\n';
          else {
            if (c.tagName === 'DIV' && s && !s.endsWith('\n')) s += '\n';
            walk(c);
          }
        }
      }
    };
    walk(pre);
    return s.replace(/ /g, ' ');
  }

  function codeMd(pre, lang) {
    if (!lang) {
      const code = pre.querySelector('code');
      const m = code && /language-([\w+#.-]+)/.exec(code.className);
      if (m) lang = m[1];
    }
    const text = codeText(pre).replace(/\n$/, '');
    const longest = Math.max(2, ...(text.match(/^[ \t]*`{3,}/gm) || []).map((r) => r.trim().length));
    const fence = '`'.repeat(longest + 1);
    return `${fence}${lang || ''}\n${text}\n${fence}`;
  }

  function listMd(list) {
    const ordered = list.tagName === 'OL';
    let n = ordered ? Number(list.getAttribute('start') || 1) : 0;
    // 紧挨着的同类列表换用另一种标记，否则重新解析时会合并成一个列表
    let alt = false;
    for (let p = list.previousElementSibling; p && p.tagName === list.tagName; p = p.previousElementSibling) alt = !alt;
    const loose = Array.from(list.children).some((li) => li.tagName === 'LI' && li.querySelector(':scope > p'));
    const items = [];
    for (const child of list.children) {
      if (child.tagName === 'LI') {
        items.push(liMd(child, ordered ? `${n++}${alt ? ')' : '.'} ` : (alt ? '* ' : '- '), loose));
      } else if ((child.tagName === 'UL' || child.tagName === 'OL') && items.length) {
        // 缩进命令产生的 ul > ul，挂到上一项下面
        const last = items[items.length - 1];
        const pad = ' '.repeat(last.indent);
        last.text += `\n${listMd(child).split('\n').map((l) => (l ? pad + l : l)).join('\n')}`;
      }
    }
    return items.map((it) => it.text).join(loose ? '\n\n' : '\n');
  }

  function liMd(li, marker, loose) {
    const box = li.querySelector(':scope > input[type="checkbox"], :scope > p:first-child > input[type="checkbox"]');
    const task = box ? (box.checked ? '[x] ' : '[ ] ') : '';
    const lines = blocksMd(li, loose ? '\n\n' : '\n').split('\n');
    const pad = ' '.repeat(marker.length);
    const first = `${marker}${task}${lines[0] || ''}`.trimEnd();
    return { text: [first, ...lines.slice(1).map((l) => (l ? pad + l : l))].join('\n'), indent: marker.length };
  }

  function tableMd(table) {
    const rows = Array.from(table.rows);
    if (!rows.length) return '';
    const prev = ctx.table;
    ctx.table = true;
    const cells = rows.map((r) => Array.from(r.cells).map((c) => inlineMd(c).replace(/\s*\n\s*/g, ' ').trim()));
    ctx.table = prev;
    const cols = Math.max(...cells.map((r) => r.length));
    const head = Array.from(rows[0].cells);
    const delim = Array.from({ length: cols }, (_, i) => {
      const al = head[i] ? (head[i].style.textAlign || head[i].getAttribute('align') || '') : '';
      return al === 'center' ? ':---:' : al === 'right' ? '---:' : al === 'left' ? ':---' : '---';
    });
    const line = (r) => `| ${Array.from({ length: cols }, (_, i) => r[i] || '').join(' | ')} |`;
    return [line(cells[0]), `| ${delim.join(' | ')} |`, ...cells.slice(1).map(line)].join('\n');
  }

  function htmlToMd(html) {
    const doc = new DOMParser().parseFromString(html, 'text/html');
    ctx.paste = true;
    try {
      return blocksMd(doc.body);
    } finally {
      ctx.paste = false;
    }
  }

  // ----- 编辑交互 -----
  function textBefore(block) {
    const sel = window.getSelection();
    if (!sel.rangeCount || !sel.isCollapsed) return null;
    const r = document.createRange();
    r.selectNodeContents(block);
    r.setEnd(sel.anchorNode, sel.anchorOffset);
    return r.toString();
  }

  // 删掉块开头到光标的 Markdown 标记（直接改 DOM：WebKit 对清空后的段落执行 formatBlock 会丢失光标）
  function removeBefore(block) {
    const sel = window.getSelection();
    const r = document.createRange();
    r.selectNodeContents(block);
    r.setEnd(sel.anchorNode, sel.anchorOffset);
    r.deleteContents();
  }

  // 用新元素替换段落，保留段落内容，光标放到开头
  function replaceBlock(block, el, holder = el) {
    holder.append(...block.childNodes);
    if (!holder.textContent && !holder.querySelector('img')) {
      holder.replaceChildren(document.createElement('br'));
    }
    block.replaceWith(el);
    caretAt(holder, false);
  }

  function toList(block, tag, start) {
    const li = document.createElement('li');
    const prev = block.previousElementSibling;
    if (prev && prev.tagName === tag.toUpperCase() && !start) {
      // 紧接在同类列表后面：并入该列表
      block.remove();
      prev.appendChild(li);
      li.appendChild(document.createElement('br'));
      caretAt(li, false);
      return;
    }
    const list = document.createElement(tag);
    if (start && start !== '1') list.setAttribute('start', start);
    list.appendChild(li);
    replaceBlock(block, list, li);
  }

  // 行首输入 Markdown 标记 + 空格，转换为对应格式（# 标题、- 列表、1. 有序、> 引用、[ ] 任务）
  function shortcutOnSpace() {
    const block = selClosest('p, li');
    if (!block || selClosest('pre, td, th')) return false;
    const before = textBefore(block);
    if (before === null) return false;
    let m;
    if (block.tagName === 'P' && !block.closest('li')) {
      if ((m = /^(#{1,6})$/.exec(before))) {
        removeBefore(block);
        replaceBlock(block, document.createElement(`h${m[1].length}`));
        return true;
      }
      if (/^[-*+]$/.test(before)) {
        removeBefore(block);
        toList(block, 'ul');
        return true;
      }
      if ((m = /^(\d{1,9})[.)]$/.exec(before))) {
        removeBefore(block);
        toList(block, 'ol', m[1]);
        return true;
      }
      if (before === '>') {
        removeBefore(block);
        const quote = document.createElement('blockquote');
        const p = document.createElement('p');
        quote.appendChild(p);
        replaceBlock(block, quote, p);
        return true;
      }
    }
    if (selClosest('li') && (m = /^\[([ xX]?)\]$/.exec(before))) {
      removeBefore(block);
      const box = toggleTask(m[1].toLowerCase() === 'x');
      if (box) {
        const r = document.createRange();
        r.setStartAfter(box);
        r.collapse(true);
        window.getSelection().removeAllRanges();
        window.getSelection().addRange(r);
      }
      return true;
    }
    return false;
  }

  // 单独一行 ```lang 回车 → 代码块；--- 回车 → 分割线
  function shortcutOnEnter() {
    const block = selClosest('p');
    if (!block || block.closest('li, blockquote, td, th')) return false;
    const text = block.textContent.trim();
    let m;
    if ((m = /^(?:```|~~~)\s*([\w+#.-]*)$/.exec(text))) {
      const cb = makeCodeBlock('', m[1].toLowerCase());
      block.replaceWith(cb);
      caretAt(cb.querySelector('code'), false);
      return true;
    }
    if (/^(?:-{3,}|\*{3,}|_{3,})$/.test(text)) {
      const p = emptyP();
      block.replaceWith(document.createElement('hr'), p);
      caretAt(p, false);
      return true;
    }
    return false;
  }

  // 代码块末尾的空行再回车：跳出代码块
  function exitCodeBlock(pre) {
    const sel = window.getSelection();
    if (!sel.isCollapsed) return false;
    const r = document.createRange();
    r.selectNodeContents(pre);
    r.setEnd(sel.anchorNode, sel.anchorOffset);
    const before = r.toString();
    const after = pre.textContent.slice(before.length);
    if (after.replace(/\n$/, '') !== '' || !before.endsWith('\n')) return false;
    exec('delete');
    const block = pre.closest('.code-block') || pre;
    let next = block.nextElementSibling;
    if (!next || next.tagName !== 'P') {
      next = emptyP();
      block.after(next);
    }
    caretAt(next, false);
    return true;
  }

  function makeCodeBlock(text, lang) {
    const wrap = document.createElement('div');
    wrap.className = 'code-block';
    const label = document.createElement('span');
    label.className = 'code-lang';
    label.contentEditable = 'false';
    label.textContent = lang || '';
    const pre = document.createElement('pre');
    const code = document.createElement('code');
    code.className = 'hljs';
    code.textContent = `${text}\n`;
    pre.appendChild(code);
    wrap.append(label, pre);
    return wrap;
  }

  function rehighlight(pre) {
    const code = pre.querySelector('code');
    if (!code) return;
    const wrap = pre.closest('.code-block');
    const label = wrap && wrap.querySelector('.code-lang');
    const lang = (label ? label.textContent : '').trim().toLowerCase();
    const text = codeText(pre);
    if (lang && window.hljs && hljs.getLanguage(lang)) {
      code.innerHTML = highlightedCode(text, lang);
    } else {
      code.textContent = text;
    }
  }

  // 光标在块内的字符偏移，DOM 结构调整后用来恢复光标
  function caretOffset(block) {
    const t = textBefore(block);
    return t === null ? 0 : t.length;
  }

  function restoreCaret(el, offset) {
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT);
    let left = offset;
    for (let n = walker.nextNode(); n; n = walker.nextNode()) {
      if (left <= n.data.length) {
        const r = document.createRange();
        r.setStart(n, left);
        r.collapse(true);
        window.getSelection().removeAllRanges();
        window.getSelection().addRange(r);
        return;
      }
      left -= n.data.length;
    }
    caretAt(el, true);
  }

  // 列表切换（直接改 DOM：WebKit 的 insertUnorderedList 会把列表生成在段落内部）
  function toggleList(tag) {
    const TAG = tag.toUpperCase();
    const li = selClosest('li');
    if (li && li.parentElement) {
      const list = li.parentElement;
      if (list.tagName !== TAG) {
        // 换列表类型
        const next = document.createElement(tag);
        if (list.className) next.className = list.className;
        next.append(...list.childNodes);
        const offset = caretOffset(li);
        list.replaceWith(next);
        restoreCaret(li, offset);
        return li;
      }
      const offset = caretOffset(li);
      const box = li.querySelector(':scope > input[type="checkbox"], :scope > p:first-child > input[type="checkbox"]');
      if (box) {
        // 任务项点「无序列表」：去掉勾选框，变回普通列表项
        box.remove();
        li.classList.remove('task-item');
        if (!list.querySelector('.task-item')) list.classList.remove('task-list');
        restoreCaret(li, offset);
        return li;
      }
      // 取消当前项的列表：拆成段落，后面的项另成一个列表
      const rest = [];
      for (let n = li.nextElementSibling; n; n = n.nextElementSibling) rest.push(n);
      const blocks = blockUnits(li).map((u) => {
        if (u.el) return u.el;
        const p = document.createElement('p');
        p.append(...u.inline);
        return p;
      });
      if (!blocks.length) blocks.push(emptyP());
      list.after(...blocks);
      if (rest.length) {
        const tail = document.createElement(tag);
        if (list.className) tail.className = list.className;
        tail.append(...rest);
        blocks[blocks.length - 1].after(tail);
      }
      li.remove();
      if (!list.children.length) list.remove();
      restoreCaret(blocks[0], offset);
      return null;
    }
    // 段落 / 标题转为列表：选区覆盖的同级块每块一项
    const sel = window.getSelection();
    const start = selClosest('p, h1, h2, h3, h4, h5, h6');
    if (!start || !sel.rangeCount) return null;
    const endNode = sel.getRangeAt(0).endContainer;
    const endEl = endNode.nodeType === 1 ? endNode : endNode.parentElement;
    const end = (endEl && endEl.closest('p, h1, h2, h3, h4, h5, h6')) || start;
    const blocks = [];
    for (let n = start; n; n = n.nextElementSibling) {
      if (/^(P|H[1-6])$/.test(n.tagName)) blocks.push(n);
      if (n === end) break;
    }
    const offset = caretOffset(start);
    const prev = start.previousElementSibling;
    const list = prev && prev.tagName === TAG && !prev.classList.contains('task-list') ? prev : document.createElement(tag);
    if (list !== prev) start.before(list);
    let first = null;
    for (const b of blocks) {
      const item = document.createElement('li');
      item.append(...b.childNodes);
      if (!item.textContent && !item.querySelector('img')) item.replaceChildren(document.createElement('br'));
      list.appendChild(item);
      b.remove();
      if (!first) first = item;
    }
    // 与后面紧邻的同类列表合并
    const after = list.nextElementSibling;
    if (after && after.tagName === TAG && after.className === list.className) {
      list.append(...after.childNodes);
      after.remove();
    }
    if (first) restoreCaret(first, offset);
    return first;
  }

  function toggleTask(checked) {
    let li = selClosest('li');
    if (!li) {
      li = toggleList('ul');
      if (!li) return null;
    }
    const holder = li.firstElementChild && li.firstElementChild.tagName === 'P' ? li.firstElementChild : li;
    const box = holder.querySelector(':scope > input[type="checkbox"]');
    if (box) {
      box.remove();
      li.classList.remove('task-item');
      if (!li.parentElement?.querySelector('.task-item')) li.parentElement?.classList.remove('task-list');
      return null;
    }
    const b = document.createElement('input');
    b.type = 'checkbox';
    if (checked) {
      b.checked = true;
      b.setAttribute('checked', '');
    }
    holder.prepend(b);
    li.classList.add('task-item');
    if (li.parentElement) li.parentElement.classList.add('task-list');
    return b;
  }

  function toggleQuote() {
    const q = selClosest('blockquote');
    if (!q) {
      exec('formatBlock', 'blockquote');
      return;
    }
    let first;
    if (blockUnits(q).some((u) => u.el)) {
      first = q.firstElementChild;
      q.replaceWith(...q.childNodes);
    } else {
      first = document.createElement('p');
      first.append(...q.childNodes);
      q.replaceWith(first);
    }
    if (first) caretAt(first, false);
  }

  function toggleInlineCode() {
    if (selClosest('pre')) return;
    const code = selClosest('code');
    if (code) {
      const t = document.createTextNode(code.textContent);
      code.replaceWith(t);
      const r = document.createRange();
      r.selectNodeContents(t);
      window.getSelection().removeAllRanges();
      window.getSelection().addRange(r);
      return;
    }
    const sel = window.getSelection();
    if (sel.isCollapsed) return;
    exec('insertHTML', `<code>${escapeHtml(sel.toString())}</code>`);
  }

  function toggleCodeBlock() {
    const pre = selClosest('pre');
    if (pre) {
      const wrap = pre.closest('.code-block') || pre;
      const ps = codeText(pre).replace(/\n$/, '').split('\n').map((l) => {
        const p = document.createElement('p');
        if (l) p.textContent = l; else p.appendChild(document.createElement('br'));
        return p;
      });
      wrap.replaceWith(...ps);
      caretAt(ps[0], false);
      return;
    }
    const sel = window.getSelection();
    if (!sel.rangeCount) return;
    const r = sel.getRangeAt(0);
    const first = topOf(r.startContainer);
    const last = topOf(r.endContainer) || first;
    if (!first) return;
    const tops = [];
    for (let n = first; n; n = n.nextSibling) {
      tops.push(n);
      if (n === last) break;
    }
    const simple = tops.every((n) => n.nodeType === 3 || /^(P|H[1-6])$/.test(n.tagName));
    const cb = makeCodeBlock(simple ? tops.map((n) => n.textContent).join('\n') : '', '');
    if (simple) {
      first.before(cb);
      tops.forEach((n) => n.remove());
    } else {
      last.after(cb);
    }
    caretAt(cb.querySelector('code'), false);
  }

  // 在当前块后插入；当前块是空段落时直接替换
  function insertBlocks(...nodes) {
    const sel = window.getSelection();
    const top = sel.rangeCount ? topOf(sel.anchorNode) : null;
    if (top && top.nodeType === 1 && top.tagName === 'P' && !top.textContent.trim() && !top.querySelector('img')) {
      top.replaceWith(...nodes);
    } else if (top) {
      top.after(...nodes);
    } else {
      $content().append(...nodes);
    }
  }

  function insertHr() {
    const p = emptyP();
    insertBlocks(document.createElement('hr'), p);
    caretAt(p, false);
  }

  function insertTable() {
    const wrap = document.createElement('div');
    wrap.className = 'table-wrap';
    const row = (tag, texts) => `<tr>${texts.map((t) => `<${tag}>${t || '<br>'}</${tag}>`).join('')}</tr>`;
    wrap.innerHTML = `<table><thead>${row('th', ['列 1', '列 2', '列 3'])}</thead><tbody>${row('td', ['', '', ''])}${row('td', ['', '', ''])}</tbody></table>`;
    insertBlocks(wrap, emptyP());
    selectCell(wrap.querySelector('th'));
  }

  function selectCell(cell) {
    const r = document.createRange();
    r.selectNodeContents(cell);
    if (!cell.textContent) r.collapse(true);
    window.getSelection().removeAllRanges();
    window.getSelection().addRange(r);
  }

  // 表格里 Tab / ⇧Tab 切换单元格，最后一格 Tab 追加一行
  function moveCell(cell, delta) {
    const table = cell.closest('table');
    const cells = Array.from(table.querySelectorAll('th, td'));
    const i = cells.indexOf(cell) + delta;
    if (i < 0) return;
    if (i < cells.length) {
      selectCell(cells[i]);
      return;
    }
    const tr = document.createElement('tr');
    for (let k = 0; k < cell.parentElement.cells.length; k++) {
      const td = document.createElement('td');
      td.appendChild(document.createElement('br'));
      tr.appendChild(td);
    }
    (table.tBodies[0] || table.createTBody()).appendChild(tr);
    selectCell(tr.cells[0]);
  }

  function format(cmd) {
    if (!editable) return false;
    const root = $content();
    const sel = window.getSelection();
    if (!sel.rangeCount || !root.contains(sel.anchorNode)) caretAt(root.lastElementChild || root, true);
    const inPre = !!selClosest('pre');
    switch (cmd) {
      case 'bold': if (!inPre) exec('bold'); break;
      case 'italic': if (!inPre) exec('italic'); break;
      case 'strike': if (!inPre) exec('strikeThrough'); break;
      case 'code': toggleInlineCode(); break;
      case 'p': case 'h1': case 'h2': case 'h3': case 'h4': case 'h5': case 'h6': {
        if (inPre) break;
        const h = selClosest('h1, h2, h3, h4, h5, h6');
        exec('formatBlock', cmd !== 'p' && h && h.tagName.toLowerCase() === cmd ? 'p' : cmd);
        break;
      }
      case 'quote': if (!inPre) toggleQuote(); break;
      case 'ul': if (!inPre) toggleList('ul'); break;
      case 'ol': if (!inPre) toggleList('ol'); break;
      case 'task': if (!inPre) toggleTask(false); break;
      case 'codeblock': toggleCodeBlock(); break;
      case 'hr': insertHr(); break;
      case 'table': insertTable(); break;
      case 'addRow': case 'addCol': case 'delRow': case 'delCol': case 'delTable': tableOp(cmd); break;
      default: return false;
    }
    updateToolbar();
    reportState();
    return true;
  }

  // 表格增删行列
  function tableOp(op) {
    const cell = selClosest('td, th');
    if (!cell) return;
    const row = cell.parentElement;
    const table = cell.closest('table');
    const idx = Array.from(row.cells).indexOf(cell);
    const blank = (tag, align) => {
      const c = document.createElement(tag);
      if (align) c.style.textAlign = align;
      c.appendChild(document.createElement('br'));
      return c;
    };
    const alignOf = (i) => (table.rows[0] && table.rows[0].cells[i] ? table.rows[0].cells[i].style.textAlign : '');
    switch (op) {
      case 'addRow': {
        const tr = document.createElement('tr');
        for (let i = 0; i < row.cells.length; i++) tr.appendChild(blank('td', alignOf(i)));
        if (row.parentElement.tagName === 'THEAD') {
          const body = table.tBodies[0] || table.createTBody();
          body.insertBefore(tr, body.firstChild);
        } else {
          row.after(tr);
        }
        selectCell(tr.cells[idx]);
        break;
      }
      case 'addCol':
        for (const r of table.rows) {
          const c = blank(r.parentElement.tagName === 'THEAD' ? 'th' : 'td', alignOf(idx));
          if (r.cells[idx]) r.cells[idx].after(c); else r.appendChild(c);
        }
        selectCell(row.cells[idx + 1]);
        break;
      case 'delRow': {
        if (row.parentElement.tagName === 'THEAD') return; // 表头行不能删
        const next = row.nextElementSibling || row.previousElementSibling || table.rows[0];
        row.remove();
        if (next && next.cells.length) selectCell(next.cells[Math.min(idx, next.cells.length - 1)]);
        break;
      }
      case 'delCol':
        if (row.cells.length <= 1) {
          removeTable(table);
          return;
        }
        for (const r of Array.from(table.rows)) if (r.cells[idx]) r.cells[idx].remove();
        selectCell(row.cells[Math.min(idx, row.cells.length - 1)]);
        break;
      case 'delTable':
        removeTable(table);
        break;
      default:
    }
  }

  function removeTable(table) {
    const p = emptyP();
    (table.closest('.table-wrap') || table).replaceWith(p);
    caretAt(p, false);
  }

  function rememberImageSelection() {
    const sel = window.getSelection();
    const range = sel.rangeCount && sel.getRangeAt(0);
    imageRange = range && $content().contains(range.commonAncestorContainer) ? range.cloneRange() : null;
  }

  function selectRange(range) {
    const sel = window.getSelection();
    sel.removeAllRanges();
    sel.addRange(range);
  }

  // 以选区所在元素作为编辑根，避免 WebKit 的 insertHTML 拆开引用、链接或给标题重复套用字号。
  function insertInlineImages(root, range, html) {
    const node = range.commonAncestorContainer;
    const host = node.nodeType === 1 ? node : node.parentElement;
    if (host === root) return exec('insertHTML', html);
    const wasInline = getComputedStyle(host).display === 'inline';
    const style = host.getAttribute('style');
    const editableAttr = host.getAttribute('contenteditable');
    root.contentEditable = 'false';
    host.contentEditable = 'true';
    // WebKit 会给行内编辑根补一个换行。
    if (wasInline) host.style.display = 'block';
    try {
      host.focus({ preventScroll: true });
      selectRange(range);
      return exec('insertHTML', html);
    } finally {
      const sel = window.getSelection();
      const caret = sel.rangeCount && sel.getRangeAt(0).cloneRange();
      if (wasInline) {
        if (style === null) host.removeAttribute('style'); else host.setAttribute('style', style);
      }
      if (editableAttr === null) host.removeAttribute('contenteditable'); else host.setAttribute('contenteditable', editableAttr);
      root.contentEditable = 'true';
      root.focus({ preventScroll: true });
      if (caret) selectRange(caret);
    }
  }

  function insertImages(markdown) {
    if (!editable || !markdown) return;
    const root = $content();
    root.focus({ preventScroll: true });
    const sel = window.getSelection();
    if (imageRange && root.contains(imageRange.commonAncestorContainer)) {
      selectRange(imageRange);
    } else if (!sel.rangeCount || !root.contains(sel.anchorNode)) {
      caretAt(root.lastElementChild || root, true);
    }
    imageRange = null;
    const range = sel.getRangeAt(0);
    const atom = selClosest('[contenteditable="false"]');
    if (atom) {
      range.setStartAfter(atom);
      range.collapse(true);
      selectRange(range);
    }
    // 撤销到原始块时复用对应源码，保留原来的粗体标记、表格空格等写法。
    const top = topOf(range.commonAncestorContainer);
    if (top?.nodeType === 1 && !dirty.has(top) && !originalImageBlocks.has(top)) {
      originalImageBlocks.set(top, blockMd(top));
    }
    if (selClosest('pre, code')) {
      exec('insertText', markdown);
    } else {
      const box = document.createElement('div');
      box.innerHTML = md.renderInline(markdown);
      resolveURLs(box);
      insertInlineImages(root, range, box.innerHTML);
    }
    reportState();
  }

  // 光标所在位置的格式，供顶部工具栏高亮当前状态
  let lastState = '';
  let stateFrame = 0;
  function reportState() {
    if (stateFrame || !editable) return;
    stateFrame = requestAnimationFrame(() => {
      stateFrame = 0;
      sendState();
    });
  }
  function sendState() {
    if (!editable) return;
    const sel = window.getSelection();
    const inside = !!(sel && sel.rangeCount && $content().contains(sel.anchorNode));
    const at = (q) => (inside ? selClosest(q) : null);
    const pre = at('pre');
    const h = at('h1, h2, h3, h4, h5, h6');
    const li = at('li');
    let list = '';
    if (li) {
      const task = li.querySelector(':scope > input[type="checkbox"], :scope > p:first-child > input[type="checkbox"]');
      list = task ? 'task' : (li.parentElement && li.parentElement.tagName === 'OL' ? 'ol' : 'ul');
    }
    const state = {
      canUndo: undoStack.length > 0, canRedo: redoStack.length > 0,
      inside,
      block: pre ? 'pre' : (h ? h.tagName.toLowerCase() : 'p'),
      bold: !!at('b, strong'),
      italic: !!at('i, em'),
      strike: !!at('s, del, strike'),
      code: !pre && !!at('code'),
      link: !!at('a'),
      quote: !!at('blockquote'),
      table: !!at('table'),
      list,
    };
    const key = JSON.stringify(state);
    if (key === lastState) return;
    lastState = key;
    post({ type: 'formatState', state });
  }

  function linkInfo() {
    const sel = window.getSelection();
    savedRange = sel.rangeCount && $content().contains(sel.anchorNode) ? sel.getRangeAt(0).cloneRange() : null;
    const a = selClosest('a');
    return { href: a ? (a.getAttribute('data-mp-href') || a.getAttribute('href') || '') : '', hasLink: !!a };
  }

  function applyLink(url) {
    if (!editable) return;
    if (savedRange) {
      const sel = window.getSelection();
      sel.removeAllRanges();
      sel.addRange(savedRange);
      savedRange = null;
    }
    const a = selClosest('a');
    if (!url) {
      if (a) {
        const r = document.createRange();
        r.selectNodeContents(a);
        window.getSelection().removeAllRanges();
        window.getSelection().addRange(r);
        exec('unlink');
      }
      return;
    }
    if (a) {
      a.setAttribute('href', url);
      a.removeAttribute('data-mp-href');
    } else if (window.getSelection().isCollapsed) {
      exec('insertHTML', `<a href="${escapeHtml(url)}">${escapeHtml(url)}</a>`);
    } else {
      exec('createLink', url);
    }
    const root = $content();
    if (isRelative(url)) resolveURLs(root);
    if (a) {
      // The observer intentionally ignores href changes.
      dirty.add(topOf(a) || a);
      editedSinceRender = true;
      changedStructure = true;
      emit();
    }
  }

  function setCodeLang(lang) {
    const label = codeLangTarget;
    codeLangTarget = null;
    if (!label || !label.isConnected) return;
    label.textContent = String(lang || '').trim().toLowerCase();
    const pre = label.parentElement && label.parentElement.querySelector('pre');
    if (pre) rehighlight(pre);
  }

  function onEditClick(e) {
    const root = $content();
    if (!root.contains(e.target)) return;
    const box = e.target.closest('input[type="checkbox"]');
    if (box) {
      box.toggleAttribute('checked', box.checked);
      return;
    }
    const label = e.target.closest('.code-lang');
    if (label) {
      codeLangTarget = label;
      post({ type: 'codeLang', lang: label.textContent.trim() });
      return;
    }
    // ⌘ 点击打开链接
    const a = e.target.closest('a[href]');
    if (a && e.metaKey) {
      e.preventDefault();
      const href = a.getAttribute('href');
      if (href.startsWith('#')) {
        const target = document.getElementById(safeDecode(href.slice(1)));
        if (target) target.scrollIntoView({ behavior: 'smooth', block: 'start' });
      } else {
        post({ type: 'openLink', href: a.href });
      }
    }
  }

  document.addEventListener('keydown', (e) => {
    if (!editable || composing || e.isComposing || e.keyCode === 229 || !$content().contains(e.target)) return;
    if (e.metaKey && e.key.toLowerCase() === 'z' && !e.altKey && !e.ctrlKey) {
      e.preventDefault();
      replay(!e.shiftKey);
      return;
    }
    const plain = !e.metaKey && !e.ctrlKey && !e.altKey;
    const pre = selClosest('pre');
    if (e.key === 'Enter' && plain) {
      if (pre) {
        e.preventDefault();
        if (!e.shiftKey && exitCodeBlock(pre)) return;
        // WebKit 的 insertText('\n') 会拆分段落；insertLineBreak 在 pre 中插入换行符
        exec('insertLineBreak');
      } else if (selClosest('td, th')) {
        e.preventDefault();
      } else if (!e.shiftKey && shortcutOnEnter()) {
        e.preventDefault();
      }
      return;
    }
    if (e.key === 'Tab' && plain) {
      const cell = selClosest('td, th');
      if (pre) {
        e.preventDefault();
        if (!e.shiftKey) exec('insertText', '    ');
      } else if (cell) {
        e.preventDefault();
        moveCell(cell, e.shiftKey ? -1 : 1);
      } else if (selClosest('li')) {
        e.preventDefault();
        exec(e.shiftKey ? 'outdent' : 'indent');
      }
      return;
    }
    if (e.key === ' ' && plain && !e.shiftKey && !pre && shortcutOnSpace()) e.preventDefault();
  });

  function pasteImage(e, transfer) {
    const file = Array.from(transfer?.files || []).find(file => /^image\/(png|jpeg|gif|webp|heic|tiff)$/.test(file.type));
    if (!editable || !e.isTrusted || !file) return false;
    e.preventDefault();
    if (file.size > 25 * 1024 * 1024) { post({ type: 'imageTooLarge' }); return true; }
    const range = e.type === 'drop' && document.caretRangeFromPoint(e.clientX, e.clientY);
    if (range && $content().contains(range.startContainer)) selectRange(range);
    rememberImageSelection();
    const revision = renderRevision;
    const reader = new FileReader();
    reader.onload = () => {
      if (revision === renderRevision) post({ type: 'image', data: reader.result.split(',')[1] });
    };
    reader.readAsDataURL(file);
    return true;
  }
  document.addEventListener('dragover', e => { if (editable && e.dataTransfer?.types.includes('Files')) e.preventDefault(); });
  document.addEventListener('drop', e => pasteImage(e, e.dataTransfer));
  // 粘贴：外部富文本先转成 Markdown 再渲染，只保留 Markdown 能表达的格式；纯文本按 Markdown 解析
  document.addEventListener('paste', (e) => {
    if (!editable || !$content().contains(e.target) || !e.clipboardData) return;
    e.preventDefault();
    const dt = e.clipboardData;
    if (pasteImage(e, dt)) return;
    const text = dt.getData('text/plain');
    if (selClosest('pre')) {
      exec('insertText', text);
      return;
    }
    const html = dt.getData('text/html');
    let src = html ? htmlToMd(html) : text;
    if (!src.trim()) {
      if (text) exec('insertText', text);
      return;
    }
    const inCell = !!selClosest('td, th');
    if (inCell) src = src.replace(/\s*\n\s*/g, ' ');
    const single = inCell || (!/\n/.test(src.trim()) && !/^(#{1,6}\s|>|[-*+]\s|\d+[.)]\s|```|~~~)/.test(src.trim()));
    const box = document.createElement('div');
    box.innerHTML = single ? md.renderInline(src.trim()) : md.render(src);
    resolveURLs(box);
    exec('insertHTML', box.innerHTML);
  });

  // ----- 选中文字时的浮动格式工具栏 -----
  const TOOLS = [
    ['p', '正文', '设为正文 ⌥⌘0'], ['h1', 'H1', '设为标题 1 ⌥⌘1'], ['h2', 'H2', '设为标题 2 ⌥⌘2'], ['h3', 'H3', '设为标题 3 ⌥⌘3'], null,
    ['bold', 'B', '切换粗体 ⌘B'], ['italic', 'I', '切换斜体 ⌘I'], ['strike', 'S', '切换删除线 ⇧⌘X'], ['code', '</>', '切换行内代码 ⌘E'], ['link', '链接', '编辑链接 ⌘K'], null,
    ['quote', '引用', '切换引用 ⇧⌘.'], ['ul', '• 列表', '切换无序列表 ⇧⌘8'], ['ol', '1. 列表', '切换有序列表 ⇧⌘7'], ['task', '☑ 任务', '切换任务列表 ⇧⌘9'], ['codeblock', '代码块', '切换代码块 ⌥⌘C'],
  ];
  let toolbar = null;
  let mouseDown = false;

  function ensureToolbar() {
    if (toolbar) return toolbar;
    toolbar = document.createElement('div');
    toolbar.className = 'mp-toolbar';
    for (const t of TOOLS) {
      if (!t) {
        const sep = document.createElement('span');
        sep.className = 'mp-sep';
        toolbar.appendChild(sep);
        continue;
      }
      const b = document.createElement('button');
      b.type = 'button';
      b.dataset.cmd = t[0];
      b.textContent = t[1];
      b.title = t[2];
      b.setAttribute('aria-label', t[2]);
      b.className = `mp-tool mp-tool-${t[0]}`;
      toolbar.appendChild(b);
    }
    toolbar.addEventListener('mousedown', (e) => e.preventDefault());
    toolbar.addEventListener('click', (e) => {
      const b = e.target.closest('button');
      if (!b) return;
      if (b.dataset.cmd === 'link') post({ type: 'link' });
      else format(b.dataset.cmd);
    });
    document.body.appendChild(toolbar);
    return toolbar;
  }

  function hideToolbar() {
    if (toolbar) toolbar.classList.remove('show');
  }

  function updateToolbar() {
    if (!editable || mouseDown) return hideToolbar();
    const sel = window.getSelection();
    if (!sel.rangeCount || sel.isCollapsed || !$content().contains(sel.anchorNode) || selClosest('pre')) return hideToolbar();
    const rect = sel.getRangeAt(0).getBoundingClientRect();
    if (!rect.width && !rect.height) return hideToolbar();
    const bar = ensureToolbar();
    bar.classList.add('show');
    const w = bar.offsetWidth;
    const h = bar.offsetHeight;
    const left = Math.max(8, Math.min(rect.left + rect.width / 2 - w / 2, window.innerWidth - w - 8));
    let top = rect.top - h - 8;
    if (top < 8) top = rect.bottom + 8;
    bar.style.left = `${left + window.scrollX}px`;
    bar.style.top = `${top + window.scrollY}px`;
    return undefined;
  }

  document.addEventListener('selectionchange', () => {
    if (!editable) return;
    const pre = selClosest('pre');
    if (pendingHighlight && pendingHighlight !== pre) {
      if (pendingHighlight.isConnected) quiet(() => rehighlight(pendingHighlight));
      pendingHighlight = null;
    } else if (activePre && activePre !== pre && activePre.isConnected && dirty.has(topOf(activePre))) {
      quiet(() => rehighlight(activePre));
    }
    activePre = pre;
    reportState();
    requestAnimationFrame(updateToolbar);
  });
  document.addEventListener('mousedown', (e) => {
    if (toolbar && toolbar.contains(e.target)) return;
    mouseDown = true;
    hideToolbar();
  });
  document.addEventListener('mouseup', () => {
    if (!mouseDown) return;
    mouseDown = false;
    requestAnimationFrame(updateToolbar);
  });

  // ---------- 带格式复制：浅色内联样式，粘贴到公众号、Notion、Word、邮件等保持排版 ----------
  const MONO = 'ui-monospace,"SF Mono",Menlo,Consolas,"Courier New",monospace';
  const BASE = 'font-family:-apple-system,BlinkMacSystemFont,"PingFang SC","Hiragino Sans GB","Microsoft YaHei","Helvetica Neue",sans-serif;font-size:15px;line-height:1.75;color:#24262D;';
  const HEAD = 'color:#16181E;line-height:1.35;';
  const STYLE = {
    h1: `${HEAD}font-size:1.9em;font-weight:700;margin:1.1em 0 .6em;`,
    h2: `${HEAD}font-size:1.45em;font-weight:700;margin:1.5em 0 .6em;padding-bottom:.3em;border-bottom:1px solid #E7E4DC;`,
    h3: `${HEAD}font-size:1.22em;font-weight:600;margin:1.4em 0 .55em;`,
    h4: `${HEAD}font-size:1.06em;font-weight:600;margin:1.3em 0 .5em;`,
    h5: 'font-size:1em;font-weight:600;color:#6B6F7B;margin:1.2em 0 .5em;',
    h6: 'font-size:1em;font-weight:600;color:#6B6F7B;margin:1.2em 0 .5em;',
    p: 'margin:0 0 1em;',
    a: 'color:#2A6FC9;text-decoration:none;border-bottom:1px solid rgba(42,111,201,.35);',
    strong: 'font-weight:700;color:#16181E;',
    em: 'font-style:italic;',
    del: 'color:#8A8F98;text-decoration:line-through;',
    mark: 'background:#FBE7A1;padding:0 .2em;border-radius:3px;',
    blockquote: 'margin:1.2em 0;padding:.2em 1em;border-left:3px solid #BCD6F0;color:#5F6370;',
    ul: 'margin:0 0 1em;padding-left:1.6em;',
    ol: 'margin:0 0 1em;padding-left:1.6em;',
    li: 'margin:.25em 0;',
    code: `font-family:${MONO};font-size:.87em;background:#F1EFE8;color:#9A3B52;padding:.15em .4em;border-radius:4px;`,
    pre: `font-family:${MONO};background:#F5F3EE;border:1px solid #E7E4DC;border-radius:8px;padding:14px 16px;margin:0 0 1.2em;overflow-x:auto;font-size:13px;line-height:1.6;white-space:pre;color:#24262D;`,
    table: 'border-collapse:collapse;margin:0 0 1.2em;font-size:.94em;',
    th: 'border:1px solid #E1DED5;padding:7px 12px;background:#F3F1EB;font-weight:600;text-align:left;color:#16181E;',
    td: 'border:1px solid #E1DED5;padding:7px 12px;text-align:left;vertical-align:top;',
    hr: 'border:none;border-top:1px solid #E7E4DC;margin:2em 0;height:0;',
    img: 'max-width:100%;border-radius:6px;',
    kbd: `font-family:${MONO};font-size:.8em;padding:.1em .4em;border:1px solid #DEDBD2;border-bottom-width:2px;border-radius:4px;background:#F5F3EE;`,
  };
  const PRE_CODE = `font-family:${MONO};background:none;color:inherit;padding:0;font-size:inherit;border-radius:0;`;
  const HL = [
    [['hljs-keyword', 'hljs-selector-tag', 'hljs-doctag', 'hljs-template-tag'], 'color:#7C3AED;'],
    [['hljs-string', 'hljs-regexp', 'hljs-template-variable'], 'color:#0F7B6C;'],
    [['hljs-number', 'hljs-literal', 'hljs-symbol', 'hljs-bullet'], 'color:#B45309;'],
    [['hljs-comment', 'hljs-quote'], 'color:#8A8F98;font-style:italic;'],
    [['hljs-title', 'hljs-section'], 'color:#2457C5;'],
    [['hljs-type', 'hljs-built_in'], 'color:#C2410C;'],
    [['hljs-attr', 'hljs-attribute', 'hljs-property', 'hljs-variable', 'hljs-params', 'hljs-selector-attr', 'hljs-selector-class', 'hljs-selector-id'], 'color:#0E6A9E;'],
    [['hljs-meta', 'hljs-subst', 'hljs-operator', 'hljs-punctuation'], 'color:#6B7280;'],
    [['hljs-name', 'hljs-tag'], 'color:#9A3B52;'],
    [['hljs-addition'], 'color:#15803D;background:rgba(21,128,61,.08);'],
    [['hljs-deletion'], 'color:#B91C1C;background:rgba(185,28,28,.08);'],
  ];

  // 去掉界面元素与内部属性
  function clean(root) {
    root.querySelectorAll('.code-copy, .code-lang').forEach((el) => el.remove());
    root.querySelectorAll('mark.mp-find, .mp-raw').forEach((el) => el.replaceWith(...el.childNodes));
    root.querySelectorAll('*').forEach((el) => {
      for (const a of Array.from(el.attributes)) {
        if (/^(data-line|data-end|data-next|data-raw|data-mp-.*|contenteditable|spellcheck)$/.test(a.name)) el.removeAttribute(a.name);
      }
    });
    return root;
  }

  function inlineStyles(root) {
    root.querySelectorAll('input[type="checkbox"]').forEach((box) => {
      box.replaceWith(document.createTextNode(box.hasAttribute('checked') ? '☑ ' : '☐ '));
    });
    root.querySelectorAll('.task-list').forEach((el) => { el.style.cssText = 'list-style:none;padding-left:.2em;'; });
    root.querySelectorAll('.table-wrap, .code-block').forEach((el) => el.replaceWith(...el.childNodes));
    for (const el of root.querySelectorAll('*')) {
      const tag = el.tagName.toLowerCase();
      let css = tag === 'code' && el.parentElement && el.parentElement.tagName === 'PRE' ? PRE_CODE : (STYLE[tag] || '');
      for (const [classes, style] of HL) {
        if (classes.some((c) => el.classList.contains(c))) { css += style; break; }
      }
      const own = el.getAttribute('style') || '';
      if (css || own) el.setAttribute('style', css + own);
      if (!el.classList.contains('task-list')) el.removeAttribute('class');
      el.removeAttribute('id');
    }
    return root;
  }

  function fragment(selectionOnly) {
    const root = document.createElement('div');
    if (!editable && blank) return root;
    const sel = window.getSelection();
    if (selectionOnly && sel && !sel.isCollapsed && $content().contains(sel.anchorNode)) {
      for (let i = 0; i < sel.rangeCount; i++) root.appendChild(sel.getRangeAt(i).cloneContents());
    } else {
      root.innerHTML = $content().innerHTML;
    }
    return clean(root);
  }

  function plainText(root) {
    const out = [];
    function newline() {
      if (out.length && !out[out.length - 1].endsWith('\n')) out.push('\n');
    }
    function walk(el) {
      if (el.nodeType === 3) { if (el.data) out.push(el.data); return; }
      if (SKIP_TAGS.has(el.tagName) || el.hidden) return;
      if (el.classList?.contains('katex')) {
        out.push(el.querySelector('annotation[encoding="application/x-tex"]')?.textContent ??
          el.querySelector('.katex-html')?.textContent ?? '');
        return;
      }
      if (el.tagName === 'BR') { out.push('\n'); return; }
      const block = BLOCK_TAGS.has(el.tagName) || el.tagName === 'TR';
      if (block) newline();
      for (const node of el.childNodes) walk(node);
      if (/^(TD|TH)$/.test(el.tagName) && el.nextElementSibling) out.push('\t');
      if (block) newline();
    }
    walk(root);
    return out.join('').replace(/\n$/, '');
  }

  // 视口顶部（留白 28px 处）对应的源码行，可带小数；在文档最顶部时为 -1。与 scrollToLine 互逆
  function anchorLine() {
    if (window.scrollY <= 0 || !blocks.length) return -1;
    const top = (i) => blocks[i].el.getBoundingClientRect().top;
    let i = lastAnchorBlock;
    // 自定义 HTML 或直接编辑后的节点布局可能没有单调性，保留文档顺序。
    if (renderedBlocks.length && !editedSinceRender) {
      if (top(i) > 28 || (i + 1 < blocks.length && top(i + 1) <= 28)) {
        i = firstAfter(blocks.length, (n) => top(n) > 28) - 1;
      }
    } else {
      const next = blocks.findIndex((_, n) => top(n) > 28);
      i = (next === -1 ? blocks.length : next) - 1;
    }
    if (i < 0) return -1;
    lastAnchorBlock = i;
    const prev = blocks[i];
    const next = blocks[i + 1];
    if (!next || next.line <= prev.line) return prev.line;
    const prevTop = top(i);
    const nextTop = top(i + 1);
    return nextTop > prevTop ? prev.line + (next.line - prev.line) * Math.min(1, (28 - prevTop) / (nextTop - prevTop)) : prev.line;
  }

  // 文档仍由 WebKit 原生滚动。滑块仅负责指示位置和鼠标拖动。
  let thumbFrame = 0;
  function scheduleThumb() {
    if (!editable || thumbFrame) return;
    thumbFrame = requestAnimationFrame(() => {
      thumbFrame = 0;
      const thumb = document.getElementById('edit-scroll-thumb');
      const viewport = document.documentElement.clientHeight;
      const height = document.documentElement.scrollHeight;
      thumb.hidden = height <= viewport;
      if (thumb.hidden) return;
      const size = Math.min(viewport, Math.max(28, viewport * viewport / height));
      const y = (viewport - size) * window.scrollY / (height - viewport);
      thumb.style.height = `${size}px`;
      thumb.style.transform = `translateY(${y}px)`;
    });
  }
  document.addEventListener('DOMContentLoaded', () => {
    const thumb = document.getElementById('edit-scroll-thumb');
    let offset = 0;
    thumb.addEventListener('pointerdown', (event) => {
      if (event.button !== 0) return;
      event.preventDefault();
      offset = event.clientY - thumb.getBoundingClientRect().top;
      thumb.setPointerCapture(event.pointerId);
    });
    thumb.addEventListener('pointermove', (event) => {
      if (!thumb.hasPointerCapture(event.pointerId)) return;
      const viewport = document.documentElement.clientHeight;
      const travel = viewport - thumb.offsetHeight;
      if (travel > 0) window.scrollTo(0, (event.clientY - offset) / travel * (document.documentElement.scrollHeight - viewport));
    });
    new ResizeObserver(scheduleThumb).observe(document.body);
  });
  window.addEventListener('scroll', scheduleThumb, { passive: true });
  window.addEventListener('resize', scheduleThumb);

  // 阅读位置锚点：宽度变化（切换预览 / 编辑、拖动分栏、缩放）和重新渲染后回到同一源码行，避免文字跳动
  let anchor = -1;
  let anchorWidth = window.innerWidth;
  let anchorFrame = 0;
  function restoreAnchor() {
    anchorWidth = window.innerWidth;
    scrollToLine(anchor, false);
  }
  window.addEventListener('scroll', () => {
    if (anchorFrame) return;
    anchorFrame = requestAnimationFrame(() => {
      anchorFrame = 0;
      highlightSection();
      // 宽度刚变化时的滚动来自重新排版，不更新锚点
      if (window.innerWidth === anchorWidth) anchor = anchorLine();
    });
  }, { passive: true });
  window.addEventListener('resize', () => {
    if (window.innerWidth !== anchorWidth) restoreAnchor();
  });

  window.MarkPeak = {
    toggleOutline, refreshImages,
    jump: id => document.getElementById(id)?.scrollIntoView(),
    syncScroll: enabled => { syncScroll = enabled; },
    undo: () => replay(true), redo: () => replay(false),
    render,
    editSnapshot: (revision) => revision === renderRevision ? { markdown, sequence: editSequence } : null,
    finishVisualEdit(revision, sequence) {
      flushEdits();
      return revision === renderRevision && sequence < editSequence ? { markdown, sequence: editSequence } : null;
    },
    scrollToLine,
    anchor: () => anchor,
    find: (q) => runFind(q, false, true),
    findStep: stepFind,
    findInfo,
    closeFind,
    format,
    rememberImageSelection,
    insertImages,
    setMode,
    focusEditor() {
      if (!editable) return;
      $content().focus({ preventScroll: true });
      lastState = '';
      reportState();
    },
    linkInfo,
    applyLink,
    setCodeLang,
    hasSelection() {
      const sel = window.getSelection();
      return !!(sel && !sel.isCollapsed && $content().contains(sel.anchorNode));
    },
    richCopy(selectionOnly) {
      const root = fragment(selectionOnly);
      const text = plainText(root);
      inlineStyles(root);
      return { html: `<div style='${BASE}'>${root.innerHTML}</div>`, text };
    },
    exportBody() {
      return fragment(false).innerHTML;
    },
    title() {
      const h = $content().querySelector('h1');
      return h ? h.textContent.trim() : '';
    },
  };
})();
