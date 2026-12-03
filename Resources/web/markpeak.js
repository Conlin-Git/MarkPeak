// MarkPeak 渲染脚本：Markdown → HTML、源码行号映射、代码块复制、带格式复制用的内联样式。
(() => {
  'use strict';

  // 节点在用到时再取：脚本在 <head> 中执行时 body 尚未解析
  const $content = () => document.getElementById('content');
  const post = (msg) => { try { window.webkit.messageHandlers.markpeak.postMessage(msg); } catch (_) { /* 非 App 环境 */ } };
  const escapeHtml = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
  const fenceLang = (info) => (info || '').trim().split(/\s+/)[0].toLowerCase();

  const md = window.markdownit({
    html: true,
    linkify: true,
    typographer: false,
    highlight(code, lang) {
      lang = fenceLang(lang);
      if (lang && window.hljs && hljs.getLanguage(lang)) {
        try {
          const body = hljs.highlight(code, { language: lang, ignoreIllegals: true }).value;
          return `<pre><code class="hljs language-${escapeHtml(lang)}">${body}</code></pre>`;
        } catch (_) { /* 退回纯文本 */ }
      }
      return `<pre><code class="hljs">${escapeHtml(code)}</code></pre>`;
    },
  });

  // 块级元素记录源码行号，用于编辑区与预览区滚动同步
  md.core.ruler.push('markpeak_source_lines', (state) => {
    for (const t of state.tokens) {
      if (t.map && (t.nesting === 1 || t.type === 'hr')) t.attrSet('data-line', String(t.map[0]));
    }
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
    for (let i = 2; i < tokens.length; i++) {
      const t = tokens[i];
      if (t.type !== 'inline' || tokens[i - 1].type !== 'paragraph_open' || tokens[i - 2].type !== 'list_item_open') continue;
      const m = /^\[([ xX])\][ \t]/.exec(t.content);
      if (!m || !t.children.length || t.children[0].type !== 'text') continue;
      t.children[0].content = t.children[0].content.slice(4);
      const box = new state.Token('html_inline', '', 0);
      box.content = `<input type="checkbox" disabled${m[1] === ' ' ? '' : ' checked'}>`;
      t.children.unshift(box);
      tokens[i - 2].attrJoin('class', 'task-item');
      for (let j = i - 3; j >= 0; j--) {
        if ((tokens[j].type === 'bullet_list_open' || tokens[j].type === 'ordered_list_open') && tokens[j].level === tokens[i - 2].level - 1) {
          if (!(tokens[j].attrGet('class') || '').includes('task-list')) tokens[j].attrJoin('class', 'task-list');
          break;
        }
      }
    }
  });

  // 代码块外包一层：语言标签 + 复制按钮
  const fence = md.renderer.rules.fence;
  md.renderer.rules.fence = (tokens, idx, options, env, self) => {
    const t = tokens[idx];
    const lang = fenceLang(t.info);
    const line = t.map ? ` data-line="${t.map[0]}"` : '';
    return `<div class="code-block"${line}>${lang ? `<span class="code-lang">${escapeHtml(lang)}</span>` : ''}`
      + `<button class="code-copy" type="button">复制</button>${fence(tokens, idx, options, env, self)}</div>\n`;
  };

  // 表格外包滚动容器
  md.renderer.rules.table_open = (tokens, idx, options, env, self) => `<div class="table-wrap">${self.renderToken(tokens, idx, options)}`;
  md.renderer.rules.table_close = (tokens, idx, options, env, self) => `${self.renderToken(tokens, idx, options)}</div>`;

  // YAML front matter 不渲染，但保留行数，保证行号映射不偏移
  const stripFrontMatter = (src) => src.replace(/^---[ \t]*\r?\n[\s\S]*?\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/, (m) => '\n'.repeat((m.match(/\n/g) || []).length));

  const isRelative = (u) => u && !/^([a-z][a-z0-9+.-]*:|#|\/\/)/i.test(u);
  let baseHref = '';
  let blocks = [];

  function resolveURLs(root) {
    if (!baseHref) return;
    for (const [sel, attr] of [['img[src]', 'src'], ['a[href]', 'href'], ['video[src]', 'src'], ['audio[src]', 'src'], ['source[src]', 'src'], ['video[poster]', 'poster']]) {
      for (const el of root.querySelectorAll(sel)) {
        const v = el.getAttribute(attr);
        if (!isRelative(v)) continue;
        try { el.setAttribute(attr, new URL(v.startsWith('/') ? `file://${v}` : v, baseHref).href); } catch (_) { /* 保留原值 */ }
      }
    }
  }

  function render(src, base) {
    baseHref = base || '';
    const text = stripFrontMatter(String(src || ''));
    if (!text.trim()) {
      $content().innerHTML = '<p class="empty-hint">空白文档 · 切换到「编辑」开始书写</p>';
      blocks = [];
      return true;
    }
    $content().innerHTML = md.render(text);
    resolveURLs($content());
    blocks = Array.from($content().querySelectorAll('[data-line]')).map((el) => ({ el, line: Number(el.dataset.line) }));
    return true;
  }

  function scrollToLine(line, atEnd) {
    if (atEnd) { window.scrollTo(0, document.documentElement.scrollHeight); return; }
    let prev = null; let next = null;
    for (const b of blocks) {
      if (b.line <= line) prev = b; else { next = b; break; }
    }
    if (!prev) { window.scrollTo(0, 0); return; }
    const top = (el) => el.getBoundingClientRect().top + window.scrollY;
    let y = top(prev.el);
    if (next && next.line > prev.line) {
      const ny = top(next.el);
      if (ny > y) y += (ny - y) * ((line - prev.line) / (next.line - prev.line));
    }
    window.scrollTo(0, Math.max(0, y - 28));
  }

  // 交互：代码块复制、页内锚点
  document.addEventListener('click', (e) => {
    const btn = e.target.closest('.code-copy');
    if (btn) {
      const code = btn.parentElement.querySelector('pre code');
      post({ type: 'copyText', text: code ? code.textContent : '' });
      btn.textContent = '已复制';
      setTimeout(() => { btn.textContent = '复制'; }, 1200);
      return;
    }
    const a = e.target.closest('a[href^="#"]');
    if (a) {
      e.preventDefault();
      const id = decodeURIComponent(a.getAttribute('href').slice(1));
      const target = id ? document.getElementById(id) || document.getElementsByName(id)[0] : null;
      if (target) target.scrollIntoView({ behavior: 'smooth', block: 'start' });
      else if (!id) window.scrollTo({ top: 0, behavior: 'smooth' });
    }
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
    root.querySelectorAll('.code-copy, .code-lang, .empty-hint').forEach((el) => el.remove());
    root.querySelectorAll('[data-line]').forEach((el) => el.removeAttribute('data-line'));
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
    const sel = window.getSelection();
    if (selectionOnly && sel && !sel.isCollapsed && $content().contains(sel.anchorNode)) {
      for (let i = 0; i < sel.rangeCount; i++) root.appendChild(sel.getRangeAt(i).cloneContents());
    } else {
      root.innerHTML = $content().innerHTML;
    }
    return clean(root);
  }

  function plainText(root) {
    root.style.cssText = 'position:fixed;left:-99999px;top:0;width:780px;white-space:normal;';
    document.body.appendChild(root);
    const text = root.innerText;
    root.remove();
    return text;
  }

  window.MarkPeak = {
    render,
    scrollToLine,
    hasSelection() {
      const sel = window.getSelection();
      return !!(sel && !sel.isCollapsed && $content().contains(sel.anchorNode));
    },
    richCopy(selectionOnly) {
      const root = fragment(selectionOnly);
      const text = plainText(root.cloneNode(true));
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
