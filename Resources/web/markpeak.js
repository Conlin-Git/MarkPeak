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

  // 只为比对源码而解析时不需要高亮
  let plainCode = false;
  const md = window.markdownit({
    html: true,
    linkify: true,
    typographer: false,
    highlight(code, lang) {
      lang = plainCode ? '' : fenceLang(lang);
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

  // README.md、main.rs 这类文件名不是网址；没有协议的只识别 www. 开头和邮箱
  md.linkify.set({ fuzzyLink: false });
  md.linkify.add('www.', {
    validate(text, pos, self) {
      const { src_host_port_strict: host, src_path: path } = self.re;
      return new RegExp(`^${host}${path}`, 'i').exec(text.slice(pos))?.[0].length || 0;
    },
    normalize(match) { match.url = `http://${match.url}`; },
  });
  // 地址渲染时会转成百分号编码，写回时用原来的写法
  const typedURLs = new Map();
  const normalizeLink = md.normalizeLink;
  md.normalizeLink = (url) => {
    const encoded = normalizeLink(url);
    if (encoded !== url) typedURLs.set(encoded, url);
    return encoded;
  };
  const typedURL = (url) => typedURLs.get(url) ?? url;

  // markdown-it 的图片说明会略过 text_special（转义字符和字符实体）。
  const renderAlt = md.renderer.renderInlineAsText;
  md.renderer.renderInlineAsText = function (tokens, options, env) {
    return renderAlt.call(this, tokens.map((t) => t.type === 'text_special' || t.type === 'mp_raw' ? { ...t, type: 'text' } : t), options, env);
  };

  // 块级元素记录源码行号，用于编辑区与预览区滚动同步
  md.core.ruler.push('markpeak_source_lines', (state) => {
    const top = [];
    for (const t of state.tokens) {
      if (t.map && (t.nesting === 1 || t.type === 'hr' || t.type === 'markpeak_math')) t.attrSet('data-line', String(t.map[0]));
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
  const slugify = (s) => s.trim().toLowerCase().replace(/[^\p{L}\p{N}\s_-]/gu, '').replace(/\s/g, '-');
  md.core.ruler.push('markpeak_heading_ids', (state) => {
    const used = new Map();
    const tokens = state.tokens;
    for (let i = 0; i < tokens.length; i++) {
      if (tokens[i].type !== 'heading_open') continue;
      const inline = tokens[i + 1];
      const text = inline && inline.children ? inline.children.filter((c) => c.type === 'text' || c.type === 'code_inline' || (c.type === 'mp_raw' && c.meta.kind !== 'src')).map((c) => c.content).join('') : '';
      let slug = slugify(text) || 'section';
      const n = used.get(slug) || 0;
      used.set(slug, n + 1);
      if (n) slug = `${slug}-${n}`;
      tokens[i].attrSet('id', slug);
    }
  });

  // 简历中「### 公司 · 职位 | 2022.03 - 至今」竖线后的内容靠右。编辑时同样是一个片段，写回时补上竖线
  md.core.ruler.push('markpeak_entry_date', (state) => {
    if (!resume) return;
    state.tokens.forEach((token, i) => {
      if (token.type !== 'heading_open' || !/^h[2-4]$/.test(token.tag)) return;
      const children = state.tokens[i + 1].children;
      const last = children[children.length - 1];
      const found = last?.type === 'text' && /^([\s\S]*?)(\s*[|｜]\s*)([^|｜]*\S)\s*$/.exec(last.content);
      if (!found) return;
      last.content = found[1];
      const date = new state.Token('mp_raw', '', 0);
      date.content = found[3];
      date.meta = { kind: 'date', bar: found[2] };
      children.push(date);
    });
  });

  // GFM 任务列表：- [ ] / - [x]
  md.core.ruler.after('inline', 'markpeak_task_lists', (state) => {
    const tokens = state.tokens;
    const lists = [];
    for (let i = 0; i < tokens.length; i++) {
      const t = tokens[i];
      if (t.type === 'bullet_list_open' || t.type === 'ordered_list_open') lists[t.level] = t;
      if (i < 2 || t.type !== 'inline' || tokens[i - 1].type !== 'paragraph_open' || tokens[i - 2].type !== 'list_item_open') continue;
      const m = /^\[([ xX])\](?:[ \t]|$)/.exec(t.content); // 刚插入、还没有文字的任务也要能读回来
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

  // CommonMark 不认 **注意：**请 这样「标点收尾、紧跟汉字」的强调。中日韩文字不用空格分词，按标点同等对待
  const CJK = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{Script=Bopomofo}]/u;
  const scanDelims = md.inline.State.prototype.scanDelims;
  md.inline.State.prototype.scanDelims = function (start, canSplitWord) {
    const found = scanDelims.call(this, start, canSplitWord);
    if (!canSplitWord) return found;
    const end = start + found.length;
    const before = Array.from(this.src.slice(Math.max(0, start - 2), start)).pop() || ' ';
    const after = end < this.posMax ? String.fromCodePoint(this.src.codePointAt(end)) : ' ';
    if (CJK.test(before) && after.trim()) found.can_open = true;
    if (CJK.test(after) && before.trim()) found.can_close = true;
    return found;
  };

  // 公式、脚注引用、[!NOTE]、[TOC] 和 [[Wiki 链接]] 由其他工具解析，其中的字符不能当成 Markdown 标记，
  // 也不能转义。解析与写回共用这一处判断
  const MATH_DISPLAY = /\$\$([\s\S]+?)\$\$/y;
  // 单美元符号内侧不允许空白，结束符不能紧跟数字（如 $10 到 $20）
  const MATH_INLINE = /\$(?![\s$])((?:\\[^\n`]|[^\\$\n`])+)\$(?![\d$])/y;
  const MARKS = /\[\^[^\]\s[]+\]|\[![a-z][\w-]*\]|\[\[[^[\]\n]+\]\]|\[toc\]/iy;
  function literalAt(src, pos) {
    const match = (re) => { re.lastIndex = pos; return re.exec(src); };
    if (src[pos] === '[') {
      const m = match(MARKS);
      return m && src[pos + m[0].length] !== '(' ? m[0] : '';
    }
    if (src[pos] !== '$' || src[pos - 1] === '$') return '';
    const display = match(MATH_DISPLAY);
    if (display?.[1].trim()) return display[0];
    const inline = match(MATH_INLINE);
    if (!inline || /\s$/.test(inline[1])) return '';
    // $HOME/$USER 是两个变量，不是公式
    if (/^[a-z_]\w*[^\w\s\\{}()]+$/i.test(inline[1]) && /[a-z_{]/i.test(src[pos + inline[0].length] || '')) return '';
    return inline[0];
  }
  md.inline.ruler.before('escape', 'markpeak_literal', (state, silent) => {
    const raw = literalAt(state.src, state.pos);
    if (!raw || state.pos + raw.length > state.posMax) return false;
    if (/^\[toc/i.test(raw) && state.env.references?.TOC) return false;
    // 查找链接文字的边界时按普通方括号计数，否则含 [^1] 的链接会失效
    if (silent && raw[0] === '[') return false;
    if (!silent) {
      const t = state.push('mp_raw', '', 0);
      t.content = raw;
      t.meta = { kind: raw[0] === '$' ? 'math' : 'mark' };
    }
    state.pos += raw.length;
    return true;
  });
  // 多行 $$ 公式独立成块，里面的 -、=、# 不会变成列表和标题
  md.block.ruler.before('fence', 'markpeak_math', (state, startLine, endLine, silent) => {
    const text = (line) => state.src.slice(state.bMarks[line] + state.tShift[line], state.eMarks[line]).trimEnd();
    if (state.sCount[startLine] - state.blkIndent >= 4 || !/^\$\$(?!.*\$\$)/.test(text(startLine))) return false;
    let line = startLine;
    do {
      line++;
      if (line >= endLine || state.isEmpty(line) || state.sCount[line] < state.blkIndent) return false;
    } while (!text(line).includes('$$'));
    if (!/^[^$]*\$\$$/.test(text(line))) return false;
    const content = state.getLines(startLine, line + 1, state.blkIndent, false).trim();
    if (!content.slice(2, -2).trim()) return false;
    if (silent) return true;
    state.line = line + 1;
    const t = state.push('markpeak_math', 'p', 0);
    t.block = true;
    t.map = [startLine, state.line];
    t.content = content;
    return true;
  }, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });
  md.renderer.rules.markpeak_math = (tokens, idx, options, env, self) => {
    const raw = escapeHtml(tokens[idx].content);
    return `<p class="mp-math-block"${self.renderAttrs(tokens[idx])}><span class="mp-math" data-mp-raw="${raw}">${raw}</span></p>\n`;
  };
  // [^1]: 说明 是脚注，不是引用链接定义
  const reference = md.block.ruler.__rules__.find((rule) => rule.name === 'reference').fn;
  md.block.ruler.at('reference', (state, line, ...rest) =>
    !state.src.startsWith('[^', state.bMarks[line] + state.tShift[line]) && reference(state, line, ...rest));

  // ==高亮==、脚注和提示块只在预览中排版。编辑时按源码显示，写回时才不会改动原来的写法
  md.inline.ruler.before('emphasis', 'markpeak_mark', (state, silent) => {
    if (silent || state.env.edit || state.src.charCodeAt(state.pos) !== 0x3D) return false;
    const found = state.scanDelims(state.pos, true);
    if (found.length !== 2) return false;
    const t = state.push('text', '', 0);
    t.content = '==';
    state.delimiters.push({ marker: 0x3D, length: 0, token: state.tokens.length - 1, end: -1, open: found.can_open, close: found.can_close });
    state.pos += 2;
    return true;
  });
  md.inline.ruler2.before('emphasis', 'markpeak_mark', (state) => {
    const pair = (delimiters) => {
      for (const start of delimiters) {
        if (start.marker !== 0x3D || start.end === -1) continue;
        for (const [index, nesting, type] of [[start.token, 1, 'mark_open'], [delimiters[start.end].token, -1, 'mark_close']]) {
          Object.assign(state.tokens[index], { type, tag: 'mark', nesting, markup: '==', content: '' });
        }
        state.env.extended = true;
      }
    };
    pair(state.delimiters);
    for (const meta of state.tokens_meta) if (meta?.delimiters) pair(meta.delimiters);
    return false;
  });

  // [^1]: 说明。后面缩进 4 格的段落也属于这条脚注，排版时统一移到文末
  md.block.ruler.before('reference', 'markpeak_footnote', (state, startLine, endLine, silent) => {
    if (state.env.edit || state.sCount[startLine] - state.blkIndent >= 4) return false;
    const start = state.bMarks[startLine] + state.tShift[startLine];
    const head = /^\[\^([^\]\s[]+)\]:[ \t]*/.exec(state.src.slice(start, state.eMarks[startLine]));
    if (!head) return false;
    if (silent) return true;
    const open = state.push('markpeak_footnote_open', 'div', 1);
    open.block = true;
    open.attrSet('class', 'mp-footnote');
    open.attrSet('data-mp-note', head[1].toLowerCase());
    const { blkIndent, parentType } = state;
    const saved = [state.bMarks[startLine], state.tShift[startLine], state.sCount[startLine]];
    state.bMarks[startLine] = start + head[0].length;
    state.tShift[startLine] = 0;
    state.blkIndent += 4;
    state.sCount[startLine] = state.blkIndent;
    state.parentType = 'footnote';
    state.md.block.tokenize(state, startLine, endLine);
    [state.bMarks[startLine], state.tShift[startLine], state.sCount[startLine]] = saved;
    state.blkIndent = blkIndent;
    state.parentType = parentType;
    open.map = [startLine, state.line];
    state.push('markpeak_footnote_close', 'div', -1).block = true;
    return true;
  }, { alt: ['paragraph', 'reference'] });

  // 能安全放进段落的行内 HTML。其余标签（<div>、<title>、泛型 List<T> 等）没有闭合时
  // 会吞掉后面的段落，编辑时按源码显示，写回时原样输出
  const VOID_TAGS = new Set(['br', 'img', 'wbr', 'source', 'track']);
  const PAIR_TAGS = new Set(['a', 'abbr', 'audio', 'b', 'bdi', 'bdo', 'big', 'cite', 'code', 'data', 'del', 'dfn', 'em', 'font', 'i',
    'ins', 'kbd', 'label', 'mark', 'picture', 'q', 'rp', 'rt', 'ruby', 's', 'samp', 'small', 'span', 'strike', 'strong', 'sub', 'sup',
    'time', 'tt', 'u', 'var', 'video']);
  const HTML_TAG = /^<(\/?)([a-z][a-z0-9-]*)(?:\s[\s\S]*)?\/?>$/i;
  const COMMENT = /^<!--(?:(?!-->)[\s\S])*-->$/;
  // 独立成块也不会影响其他块的 HTML
  const isPlainHtml = (raw) => COMMENT.test(raw) || /^<(?:br|hr|img)\b[^<>]*>$/i.test(raw) || !!soloHtml(raw);

  md.core.ruler.before('text_join', 'markpeak_inline_html', (state) => {
    for (const block of state.tokens) {
      if (block.type !== 'inline') {
        if (block.type === 'html_block' && !isPlainHtml(block.content.trim())) state.env.mixedHTML = true;
        continue;
      }
      for (const t of block.children) {
        if (t.type === 'link_open' && t.info === 'auto') t.attrSet('data-mp-auto', t.markup);
      }
      const safe = new Set();
      const stack = [];
      for (const t of block.children) {
        if (t.type !== 'html_inline') {
          // Markdown 标记与标签交叉时，交叉的标签不算成对
          if (t.nesting === 1) stack.push({ type: t.type.replace(/_open$/, '') });
          else if (t.nesting === -1) while (stack.length && stack.pop().type !== t.type.replace(/_close$/, ''));
          continue;
        }
        if (t.meta?.taskCheckbox) continue;
        const tag = HTML_TAG.exec(t.content);
        const name = tag?.[2].toLowerCase();
        if (COMMENT.test(t.content) || (tag && !tag[1] && VOID_TAGS.has(name))) safe.add(t);
        else if (!tag || !PAIR_TAGS.has(name)) continue;
        else if (!tag[1]) stack.push({ name, token: t });
        else if (stack.length && stack[stack.length - 1].name === name) {
          safe.add(stack.pop().token);
          safe.add(t);
        }
      }
      for (const t of block.children) {
        if (t.type !== 'html_inline' || t.meta?.taskCheckbox) continue;
        if (safe.has(t)) {
          // 记下原来的写法，写回时不改动属性和引号
          if (!/^<[/!]/.test(t.content)) t.content = t.content.replace(/^<[\w-]+/, (m) => `${m} data-mp-tag="${escapeHtml(t.content)}"`);
          continue;
        }
        block.meta = { ...block.meta, unsafeHTML: true };
        state.env.mixedHTML = true;
        if (!state.env.edit) continue;
        const name = state.env.paste && HTML_TAG.exec(t.content)?.[2];
        if (name && document.createElement(name) instanceof HTMLUnknownElement) {
          t.type = 'text';
          continue;
        }
        t.type = 'mp_raw';
        t.meta = { kind: 'src' };
      }
      // 写成转义或实体才有意义的字符：\$ 不是公式，\[^1] 不是脚注，&nbsp; 不是普通空格
      for (const t of block.children) {
        if (t.type !== 'text_special' || !(t.info === 'escape' ? /^[$[]$/ : /^[\s\u200b-\u200f\u2060]$/).test(t.content)) continue;
        t.type = 'mp_raw';
        t.meta = { kind: 'char' };
      }
    }
  });
  md.renderer.rules.mp_raw = (tokens, idx) => {
    const { content, markup, meta: { kind, bar } } = tokens[idx];
    const shown = escapeHtml(content);
    if (kind === 'date') return `<span class="mp-date" data-mp-raw="${escapeHtml(bar + content)}" data-mp-bar="${escapeHtml(bar)}">${shown}</span>`;
    if (kind === 'char') return `<span data-mp-raw="${escapeHtml(markup)}" data-mp-text="${shown}">${shown}</span>`;
    return `<span class="mp-${kind}" data-mp-raw="${shown}">${shown}</span>`;
  };

  // 代码块外包一层：语言标签 + 复制按钮
  const fence = md.renderer.rules.fence;
  md.renderer.rules.fence = (tokens, idx, options, env, self) => {
    const t = tokens[idx];
    const lang = fenceLang(t.info);
    const editing = env && env.editable;
    const attrs = editing && t.attrGet('data-end')
      ? ` data-line="${t.attrGet('data-line')}" data-end="${t.attrGet('data-end')}" data-next="${t.attrGet('data-next')}"`
      : (t.map ? ` data-line="${t.map[0]}"` : '');
    // 语言之外的信息（title、行号等）和原来的大小写，写回时保留
    const info = t.info.trim() !== lang ? ` data-mp-info="${escapeHtml(t.info.trim())}"` : '';
    const label = `<span class="code-lang" contenteditable="false">${escapeHtml(lang)}</span>`;
    const copy = '<button class="code-copy" type="button" title="复制这段代码" contenteditable="false">复制</button>';
    // fence 默认渲染会带上 token 的 attrs，这里清掉，只保留在外层
    const saved = t.attrs;
    t.attrs = null;
    const inner = fence(tokens, idx, options, env, self);
    t.attrs = saved;
    return `<div class="code-block"${attrs}${info}>${label}${copy}${inner}</div>\n`;
  };

  // 所见即所得：原始 HTML 块不可编辑，原样保留。列表、引用里的 HTML 块同样处理
  const imageBlock = (raw) => (/^\s*<img\b[^<>]*>\s*$/i.test(raw) ? `<p>${raw.trim()}</p>\n` : raw);
  md.renderer.rules.html_block = (tokens, idx, options, env) => {
    const t = tokens[idx];
    const out = imageBlock(t.content);
    const isolated = env && (env.edit || (env.editable && !env.mixedHTML));
    if (!isolated && (!(env && env.editable) || !t.attrGet('data-end'))) return out;
    const range = t.attrGet('data-end')
      ? ` data-line="${t.attrGet('data-line')}" data-end="${t.attrGet('data-end')}" data-next="${t.attrGet('data-next')}"` : '';
    return `<div class="mp-raw" contenteditable="false"${range} data-raw="${escapeHtml(t.content)}">${isolated ? '' : out}</div>\n`;
  };
  // 未闭合的标签只能影响自己的容器，内容单独解析后再放进去
  function fillRaw(root) {
    for (const el of root.querySelectorAll('.mp-raw:empty')) {
      const box = document.createElement('template');
      box.innerHTML = imageBlock(el.dataset.raw);
      el.append(box.content);
    }
  }

  // 表格外包滚动容器
  md.renderer.rules.table_open = (tokens, idx, options, env, self) => `<div class="table-wrap">${self.renderToken(tokens, idx, options)}`;
  md.renderer.rules.table_close = (tokens, idx, options, env, self) => `${self.renderToken(tokens, idx, options)}</div>`;

  // YAML front matter 不渲染，但保留行数，保证行号映射不偏移
  // 开头的 --- 也可能是分割线：第一行不是「键: 值」就按正文显示
  const isYAML = (text) => /^["'\p{L}\p{N}_][^:]*:(?:\s|$)/u.test(text.split(/\r?\n/).find((line) => !line.startsWith('#')) || '');
  const stripFrontMatter = (src) => src.replace(/^---[ \t]*\r?\n([\s\S]*?\r?\n)(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/,
    (m, text) => (isYAML(text) ? '\n'.repeat((m.match(/\r\n?|\n/g) || []).length) : m));

  // 简单的「键: 值」和列表排成表格，嵌套等复杂写法返回 null，按原文显示
  function frontMatter(src) {
    const text = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/.exec(src)?.[1];
    if (!text || !isYAML(text)) return null;
    const plain = (value) => value.trim().replace(/^(["'])(.*)\1$/, '$2');
    const rows = [];
    for (const line of text.split(/\r?\n/)) {
      if (!line.trim() || line.startsWith('#')) continue;
      const item = /^\s*-\s+(.*)$/.exec(line);
      const pair = /^([^\s:#-][^:]*):(?:\s+(.*))?$/.exec(line);
      const last = rows[rows.length - 1];
      if (pair && !/^[|>]/.test(pair[2] || '')) {
        const list = /^\[(.*)\]$/.exec((pair[2] || '').trim());
        rows.push({ key: plain(pair[1]), open: !pair[2]?.trim(), values: list ? list[1].split(',').map(plain).filter(Boolean) : pair[2]?.trim() ? [plain(pair[2])] : [] });
      } else if (item && last?.open && !/^[^\s"'][^"']*:\s/.test(item[1])) last.values.push(plain(item[1]));
      else return { text, rows: null };
    }
    return rows.length ? { text, rows } : null;
  }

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

  // 首次保存、另存为只改变相对路径的基准，不重新渲染，保留光标、撤销记录和未写回的输入
  function setBase(base) {
    if (baseHref === base) return;
    baseHref = base;
    for (const attr of ['src', 'href', 'poster']) {
      for (const el of $content().querySelectorAll(`[data-mp-${attr}]`)) el.setAttribute(attr, el.getAttribute(`data-mp-${attr}`));
    }
    resolveURLs($content());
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
  let references = {};
  let mixedHTML = false; // 含原始 HTML 的文档，预览与编辑的 DOM 不同
  let extended = false; // 含只在预览中排版的 ==高亮==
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

  // 让浏览器补全段落里没有闭合的标签
  function closeTags(html) {
    const box = document.createElement('template');
    box.innerHTML = html;
    return box.innerHTML;
  }

  // 全文解析负责解析跨段引用和标题重名。比较最终 HTML，确保其他段落的编辑
  // 改变引用或标题 ID 时，相应 DOM 也能更新。
  function parseBlocks(text, edit) {
    const env = { editable: true, edit };
    const tokens = md.parse(text, env);
    const groups = [];
    for (let i = 0; i < tokens.length;) {
      const start = i++;
      if (tokens[start].nesting === 1) {
        while (i < tokens.length && !(tokens[i].level === 0 && tokens[i].nesting === -1)) i++;
        if (i < tokens.length) i++;
      }
      groups.push(tokens.slice(start, i));
    }
    return { env, groups, renderTokens: (group) => md.renderer.render(group, md.options, env) };
  }
  const previewHTML = ({ groups, renderTokens }) => groups.map((group) => {
    const html = renderTokens(group);
    return group.some((t) => t.meta?.unsafeHTML) ? closeTags(html) : html;
  }).join('');

  function renderBlocks(root, text, canReuse, edit) {
    const parsed = parseBlocks(text, edit);
    const { env, groups, renderTokens } = parsed;
    references = env.references || {};
    mixedHTML = !!env.mixedHTML;
    extended = !!env.extended;
    // 预览时原始 HTML 块可以跨 Markdown 块闭合标签，作为一个 HTML 片段解析。
    // 编辑时每块各自解析：源码与顶层节点必须一一对应，否则写回会漏掉被吞进去的段落。
    if (blank || (mixedHTML && !edit)) {
      root.innerHTML = blank ? '<p><br></p>' : previewHTML(parsed);
      resolveURLs(root);
      renderedBlocks = [];
      return;
    }
    const chunks = [];
    for (const group of groups) {
      const token = group[0];
      const body = group[1];
      // Reuse only self-contained blocks. Reference links and heading IDs depend on other blocks.
      const cacheKey = token.type === 'paragraph_open' && group.length === 3 && body?.type === 'inline'
        && !body.content.includes('[') ? body.content : token.type === 'fence' ? token.content : null;
      const old = canReuse && cacheKey !== null && renderedBlocks[chunks.length];
      const mapping = cacheKey !== null ? JSON.stringify([token.type, token.attrs, token.info, token.type === 'fence' && !!window.hljs]) : null;
      if (old && old.cacheKey === cacheKey && old.mapping === mapping) {
        chunks.push(old);
        continue;
      }
      const html = renderTokens(group);
      const line = token.map?.[0] ?? 0;
      const key = token.type === 'fence'
        ? JSON.stringify(['fence', token.content, token.info, token.attrGet('data-next') - line, token.attrGet('data-end') - line])
        : html.replace(/ data-(line|end|next)="(\d+)"/g, (_, name, value) => ` data-${name}="${value - line}"`);
      const highlightReady = token.type === 'fence' ? !!window.hljs : null;
      const range = ['line', 'end', 'next'].map((name) => Number(token.attrGet('data-' + name)));
      chunks.push({ html, key, line, range, cacheKey, mapping, highlightReady });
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
      fillRaw(replacement.content);
      resolveURLs(replacement.content);
      if (prefix || suffix) {
        const first = root.children[prefix];
        const after = suffix ? previous[previous.length - suffix].el : null;
        const cut = document.createRange();
        if (first) cut.setStartBefore(first); else cut.setStart(root, root.childNodes.length);
        if (after) cut.setEndBefore(after); else cut.setEnd(root, root.childNodes.length);
        cut.deleteContents();
        cut.selectNodeContents(document.head); // 停在插入点会让每个新节点都重算一次位置，段落多时很慢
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
    layoutResume();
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
    const image = e.target.cloneNode(false);
    const turn = turnOf(e.target);
    for (const name of ['width', 'height', 'align', 'style']) image.removeAttribute(name);
    if (turn && !e.target.closest('.mp-photo')) {
      const [cos, sin] = [Math.cos, Math.sin].map((f) => Math.abs(f(turn * Math.PI / 180)));
      const ratio = e.target.naturalHeight / e.target.naturalWidth;
      image.style.cssText = `width: min(${e.target.naturalWidth}px, ${90 / (cos + ratio * sin)}vw, ${90 / (sin + ratio * cos)}vh); max-width: none; max-height: none; transform: rotate(${turn}deg);`;
    }
    lightbox.replaceChildren(image);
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

  // ---------- 简历：文首信息里写了 resume 的文稿按 A4 纸排版 ----------
  const SHEET = { width: 794, height: 1123, gap: 24 }; // 96 dpi 下的 A4
  const CV_MARGINS = { classic: [48, 62, 44], modern: [50, 58, 44], serif: [54, 68, 48] }; // 上、左右、下
  let resume = null;
  let exactSheets = false; // 导出页：不缩放、不留边
  let sheetCount = 0;
  let layoutTimer = 0;
  let resumeSent = '';
  function readResume(src) {
    const text = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/.exec(src)?.[1];
    if (!text) return null;
    const get = (key) => {
      const value = (new RegExp(`^${key}:[ \\t]*(.*)$`, 'mi').exec(text)?.[1] || '').trim();
      // 引号里的 # 是内容，不是注释
      const quoted = /^(["'])(.*?)\1(?:\s+#.*)?$/.exec(value);
      return quoted ? quoted[2] : value.replace(/\s+#.*$/, '').trim();
    };
    const style = get('resume').toLowerCase();
    if (!style || /^(false|no|off)$/.test(style)) return null;
    const color = get('color');
    const number = (key, fallback, low, high) => { const value = parseFloat(get(key)); return Number.isFinite(value) ? clamp(value, low, high) : fallback; };
    const [x, y = '50'] = (get('photo-position') || '50 50').split(/[\s,]+/);
    const percent = (value) => (Number.isFinite(parseFloat(value)) ? clamp(parseFloat(value), 0, 100) : 50);
    const shape = get('photo-shape').toLowerCase();
    return {
      style: CV_MARGINS[style] ? style : 'classic',
      color: /^#[0-9a-f]{6}$/i.test(color) ? color : '#1F4E8C',
      photo: get('photo'),
      photoWidth: number('photo-width', 26, 18, 40),
      photoZoom: number('photo-zoom', 1, 1, 5),
      photoTurn: wholeTurn(number('photo-rotate', 0, -3600, 3600)),
      photoX: percent(x),
      photoY: percent(y),
      photoShape: Object.hasOwn(PHOTO_SHAPES, shape) ? shape : 'rect',
      photoSide: get('photo-side').toLowerCase() === 'left' ? 'left' : 'right',
      onePage: /^(true|yes|on)$/i.test(get('one-page')),
      job: get('job'),
      base: get('base'),
    };
  }

  function applyResume() {
    const root = $content();
    document.body.classList.toggle('mp-resume', !!resume);
    root.classList.toggle('mp-cv', !!resume);
    if (resume) {
      const [top, side, bottom] = CV_MARGINS[resume.style];
      root.dataset.cv = resume.style;
      const vars = { accent: resume.color, top: `${top}px`, side: `${side}px`, bottom: `${bottom}px`, photo: `${(resume.photoWidth * 96 / 25.4).toFixed(1)}px`,
        'photo-ratio': `1 / ${PHOTO_SHAPES[resume.photoShape][0]}`, 'photo-radius': PHOTO_SHAPES[resume.photoShape][1] };
      for (const [name, value] of Object.entries(vars)) root.style.setProperty(`--cv-${name}`, value);
      root.toggleAttribute('data-cv-photo', !!resume.photo);
      root.toggleAttribute('data-cv-left', resume.photoSide === 'left');
      return;
    }
    clearTimeout(layoutTimer);
    root.removeAttribute('style');
    root.removeAttribute('data-cv');
    root.removeAttribute('data-cv-photo');
    root.removeAttribute('data-cv-left');
    document.getElementById('cv-layer')?.remove();
    stagePhoto('');
    sheetCount = 0;
    if (resumeSent) { resumeSent = ''; post({ type: 'resume', state: null }); }
  }

  function photoFrame() {
    const img = make('img');
    img.alt = '形象照';
    img.setAttribute('src', /^[a-z][a-z0-9+.-]*:/i.test(resume.photo) ? resume.photo : resume.photo.split('/').map(encodeURIComponent).join('/'));
    return make('span', 'mp-photo', img);
  }

  function scheduleLayout() {
    if (!resume) return;
    clearTimeout(layoutTimer);
    layoutTimer = setTimeout(layoutResume, 160);
  }

  // 块里第一处满足条件的位置：表格取整行，其余取文字所在的一行。子列表另外处理，不算在内。
  // 落在第一行（或表头下的第一行）时返回 null，应当从整块前面换页
  function firstBelow(el, below) {
    const walker = document.createTreeWalker(el, NodeFilter.SHOW_TEXT, { acceptNode: (n) => {
      const at = n.parentElement;
      return !n.data.trim() || at.closest('.code-lang, .code-copy') || (el.tagName === 'LI' && at.closest('li') !== el) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
    } });
    const range = document.createRange();
    const measure = (node, from, to) => { range.setStart(node, from); range.setEnd(node, to); return range.getBoundingClientRect(); };
    let first = null;
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      first ??= node;
      const row = node.parentElement.closest('tr');
      if (row && el.contains(row)) {
        const { top } = row.getBoundingClientRect();
        if (below(row.getBoundingClientRect())) return el.contains(first.parentElement.closest('tr')) && row.rowIndex <= (row.closest('table').tHead?.rows.length ?? 0) ? null : { el: row, top };
      } else if (below(measure(node, 0, node.data.length))) {
        const offset = firstAfter(node.data.length - 1, (k) => below(measure(node, 0, k + 1)));
        return node === first && !offset ? null : { node, offset, top: measure(node, offset, offset + 1).top || measure(node, 0, offset + 1).bottom };
      }
    }
    return null;
  }

  // 依次确定疏密、分页和缩放。屏幕上的每张纸就是 PDF 里的一页
  function layoutResume() {
    clearTimeout(layoutTimer);
    if (!resume) return;
    const root = $content();
    const scroll = window.scrollY;
    const [top, , bottom] = CV_MARGINS[resume.style];
    const limit = SHEET.height - top - bottom;
    for (const el of root.querySelectorAll('.mp-gap')) {
      const parent = el.parentNode;
      el.remove();
      if (el.tagName === 'SPAN') { parent.normalize(); find.index = null; } // 接回被拆开的文字
    }
    root.querySelectorAll('[data-mp-break]').forEach((el) => el.removeAttribute('data-mp-break'));
    const section = root.querySelector(':scope > h2');
    for (const el of root.children) el.toggleAttribute('data-mp-head', !!section && !el.classList.contains('mp-photo') && !!(el.compareDocumentPosition(section) & Node.DOCUMENT_POSITION_FOLLOWING));

    const width = document.body.clientWidth;
    const scale = exactSheets ? 1 : Math.min(1, Math.max(0.3, (width - 40) / SHEET.width));
    const left = exactSheets ? 0 : Math.max(20, (width - SHEET.width * scale) / 2);
    const offset = exactSheets ? 0 : 20;
    root.style.transform = `translate(${left}px, ${offset}px) scale(${scale})`;
    root.style.minHeight = '0';
    const origin = () => root.getBoundingClientRect().top;
    const topOf = (el) => (el.getBoundingClientRect().top - origin()) / scale;
    const bottomOf = (el) => (el.getBoundingClientRect().bottom - origin()) / scale;
    const last = Array.from(root.children).findLast((el) => !el.classList.contains('mp-photo') && (el.textContent.trim() || el.querySelector('img, svg, input') || el.tagName === 'HR'));
    const photoBottom = resume.photo ? top + resume.photoWidth * 96 / 25.4 * PHOTO_SHAPES[resume.photoShape][0] + 8 : 0;

    // t 从 -1（最紧凑，正文 9 磅）到 0（默认 10.5 磅）再到 1（最宽松）
    const density = (t) => {
      const mix = (tight, normal, loose) => (t < 0 ? normal + (normal - tight) * t : normal + (loose - normal) * t);
      root.style.setProperty('--cv-size', `${mix(12, 14, 14.8).toFixed(3)}px`);
      root.style.setProperty('--cv-line', mix(1.42, 1.62, 1.78).toFixed(4));
      root.style.setProperty('--cv-gap', mix(0.5, 1, 1.5).toFixed(4));
      root.style.setProperty('--cv-clear', '0px');
      if (photoBottom && section) root.style.setProperty('--cv-clear', `${Math.max(0, photoBottom - topOf(section)).toFixed(1)}px`);
      return last ? Math.max(bottomOf(last), section ? 0 : photoBottom) - top : 0;
    };
    let used = density(0);
    let overflow = 0;
    if (resume.onePage && last) {
      const room = limit - 1;
      if (density(1) > room) {
        used = density(-1);
        if (used > room) {
          overflow = Math.max(1, Math.ceil((used - room) / (12 * 1.42)));
        } else {
          let fits = -1;
          let over = 1;
          for (let i = 0; i < 9; i++) {
            const t = (fits + over) / 2;
            if (density(t) <= room) fits = t; else over = t;
          }
          used = density(fits);
        }
      }
    }

    // 不拆开列表项，标题不留在页尾
    const breaks = [];
    if (used > limit) {
      const end = (el) => (el.tagName === 'LI' && el.querySelector('ul, ol') ? topOf(el.querySelector('ul, ol')) : bottomOf(el));
      const tall = (el) => end(el) - topOf(el) > limit;
      const inner = (box, holder) => holder && holder !== box && box.contains(holder);
      const collect = (box) => Array.from(box.querySelectorAll('h1, h2, h3, h4, h5, h6, p, li, pre, table, hr, blockquote'))
        .filter((el) => !inner(box, el.parentElement.closest('li p, blockquote, table, pre')) && !(el.tagName === 'P' && inner(box, el.closest('li, blockquote'))) && el !== editTail)
        .flatMap((el) => (el.tagName === 'BLOCKQUOTE' && tall(el) ? collect(el) : el));
      const atoms = collect(root);
      let start = top;
      for (let i = 0; i < atoms.length; i++) {
        if (end(atoms[i]) - start <= limit) continue;
        // 一整块就比一页高时只能从中间换页，否则超出的部分不在任何一页里
        const cut = tall(atoms[i]) ? firstBelow(atoms[i], (box) => (box.bottom - origin()) / scale > start + limit) : null;
        const y = cut && (cut.top - origin()) / scale;
        if (cut && y > start + 1) {
          breaks.push({ ...cut, y });
          start = y;
          i--;
          continue;
        }
        if (topOf(atoms[i]) <= start + 1) continue;
        while (i > 0 && /^H[1-6]$/.test(atoms[i - 1].tagName) && topOf(atoms[i - 1]) > start + 1) i--;
        breaks.push({ el: atoms[i], y: topOf(atoms[i]) });
        start = topOf(atoms[i]);
        if (tall(atoms[i])) i--;
      }
    }
    sheetCount = breaks.length + 1;

    let layer = document.getElementById('cv-layer');
    if (!layer) {
      layer = make('div');
      layer.id = 'cv-layer';
      layer.setAttribute('aria-hidden', 'true');
      document.body.prepend(layer);
    }
    layer.style.transform = root.style.transform;
    const box = (className, y, height) => {
      const el = make('div', className);
      el.style.top = `${y}px`;
      if (height) el.style.height = `${height}px`;
      return el;
    };
    if (editable) {
      // 可编辑内容里不能插入空隙：一张长纸，在换页处画线
      const height = Math.max(SHEET.height, (last ? bottomOf(last) : 0) + bottom);
      root.style.minHeight = `${height}px`;
      const lines = breaks.map(({ y }, i) => {
        const line = box('mp-page-line', y - 5);
        line.dataset.page = `第 ${i + 2} 页`;
        return line;
      });
      layer.replaceChildren(box('mp-sheet', 0, height), ...lines);
      stagePhoto(`transform: ${root.style.transform}; ${root.style.cssText.match(/--cv-[^;]+;/g).join('')}`);
    } else {
      stagePhoto('');
      // 同一段文字里从后往前拆，前面的位置才不会变
      const gaps = breaks.map(({ el, node, offset }) => {
        const gap = el?.tagName === 'TR' ? make('tr', 'mp-gap', make('td')) : make(node ? 'span' : 'div', 'mp-gap');
        if (el?.tagName === 'TR') { gap.firstChild.colSpan = 100; gap.firstChild.style.cssText = 'padding: 0; border: 0;'; }
        if (node) gap.style.display = 'block';
        return { gap, el, node, offset };
      });
      for (const { gap, el, node, offset } of gaps.toReversed()) {
        if (node) { (offset ? node.splitText(offset) : node).before(gap); find.index = null; } else el.before(gap);
      }
      gaps.forEach(({ gap, el }, i) => {
        const box = el?.tagName === 'TR' ? gap.firstChild : gap;
        if (el && box === gap) el.setAttribute('data-mp-break', '');
        box.style.height = '1px';
        box.style.height = `${1 + (i + 1) * (SHEET.height + SHEET.gap) + top - (el ? topOf(el) : bottomOf(gap))}px`;
      });
      root.style.minHeight = `${sheetCount * (SHEET.height + SHEET.gap) - SHEET.gap}px`;
      layer.replaceChildren(...Array.from({ length: sheetCount }, (_, i) => box('mp-sheet', i * (SHEET.height + SHEET.gap), SHEET.height)));
    }
    root.style.marginBottom = exactSheets ? '0' : `${(offset * 2 - root.offsetHeight * (1 - scale)).toFixed(1)}px`;
    if (window.scrollY !== scroll) window.scrollTo(0, scroll);
    scheduleThumb();

    const state = { ...resume, pages: sheetCount, overflow, name: root.querySelector('h1')?.textContent.trim() || '' };
    const key = JSON.stringify(state);
    if (key !== resumeSent) { resumeSent = key; post({ type: 'resume', state }); }
  }

  const CALLOUTS = { note: '说明', tip: '提示', important: '重要', warning: '注意', caution: '警告' };
  const CALLOUT_ALIAS = { info: 'note', abstract: 'note', summary: 'note', tldr: 'note', todo: 'note', example: 'note', quote: 'note', cite: 'note',
    hint: 'tip', success: 'tip', check: 'tip', done: 'tip', question: 'important', help: 'important', faq: 'important',
    attention: 'warning', danger: 'caution', error: 'caution', failure: 'caution', fail: 'caution', missing: 'caution', bug: 'caution' };
  const make = (tag, className, ...children) => {
    const el = document.createElement(tag);
    if (className) el.className = className;
    el.append(...children);
    return el;
  };

  // 提示块、目录、脚注和文首信息：直接改预览的 DOM，切回编辑时会按源码重建
  function decorate(root, front) {
    let changed = false;
    const marks = Array.from(root.querySelectorAll('span.mp-mark'));
    for (const mark of marks) {
      const kind = /^\[!([a-z][\w-]*)\]$/i.exec(mark.textContent)?.[1].toLowerCase();
      const paragraph = mark.parentElement;
      const quote = paragraph?.parentElement;
      const type = CALLOUTS[kind] ? kind : CALLOUT_ALIAS[kind];
      if (!type || paragraph.tagName !== 'P' || quote?.tagName !== 'BLOCKQUOTE' || quote.firstElementChild !== paragraph || mark.previousSibling) continue;
      const title = make('p', 'mp-callout-title');
      let node = mark.nextSibling;
      mark.remove();
      // 标记后面同一行的文字是自定义标题，换行之后才是正文
      while (node) {
        const next = node.nextSibling;
        const end = node.nodeType === 3 ? node.data.indexOf('\n') : node.nodeName === 'BR' ? 0 : -1;
        if (end >= 0) {
          if (node.nodeType === 3) {
            title.append(node.data.slice(0, end));
            node.data = node.data.slice(end + 1);
          } else node.remove();
          break;
        }
        title.append(node);
        node = next;
      }
      if (title.firstChild?.nodeType === 3) title.firstChild.data = title.firstChild.data.replace(/^[+-](?=\s|$)/, '').trimStart();
      if (!title.textContent.trim()) title.textContent = CALLOUTS[type];
      if (!paragraph.textContent.trim() && !paragraph.querySelector('img')) paragraph.remove();
      quote.prepend(title);
      quote.classList.add('mp-callout', `mp-callout-${type}`);
      changed = true;
    }
    const headings = Array.from(root.querySelectorAll('h1, h2, h3, h4, h5, h6'));
    for (const mark of marks) {
      const paragraph = mark.parentElement;
      if (!/^\[toc\]$/i.test(mark.textContent) || paragraph?.tagName !== 'P' || paragraph.textContent.trim() !== mark.textContent) continue;
      const nav = make('nav', 'mp-toc');
      if (paragraph.dataset.line) nav.dataset.line = paragraph.dataset.line;
      const top = Math.min(...headings.map((h) => Number(h.tagName[1])));
      const levels = [nav];
      for (const heading of headings) {
        if (!heading.textContent.trim()) continue;
        const depth = Math.min(Number(heading.tagName[1]) - top + 1, levels.length);
        levels.length = depth;
        let list = levels[depth - 1].lastElementChild;
        if (list?.tagName !== 'UL') levels[depth - 1].append(list = make('ul'));
        const link = make('a', '', heading.textContent);
        link.setAttribute('href', `#${encodeURIComponent(heading.id)}`);
        const item = make('li', '', link);
        list.append(item);
        levels.push(item);
      }
      paragraph.replaceWith(nav);
      changed = true;
    }
    const notes = new Map();
    for (const el of root.querySelectorAll('.mp-footnote')) {
      const label = el.dataset.mpNote;
      notes.set(notes.has(label) ? Symbol(label) : label, { el, refs: 0, number: 0 });
    }
    if (notes.size) {
      const used = [];
      const isRef = (mark) => /^\[\^.+\]$/.test(mark.textContent) && notes.get(mark.textContent.slice(2, -1).toLowerCase());
      // 先按正文中出现的顺序编号，再处理脚注里引用的脚注
      for (const inNote of [false, true]) {
        for (const mark of marks) {
          const note = !!mark.closest('.mp-footnote') === inNote && root.contains(mark) && isRef(mark);
          if (!note) continue;
          if (!note.number) note.number = used.push(note);
          const link = make('a', '', String(note.number));
          link.id = `mp-ref-${note.number}${note.refs++ ? `-${note.refs}` : ''}`;
          link.setAttribute('href', `#mp-note-${note.number}`);
          mark.replaceWith(make('sup', 'mp-note-ref', link));
        }
      }
      for (const note of notes.values()) if (!note.number) note.number = used.push(note);
      const list = make('ol');
      for (const { el, refs, number } of used) {
        const item = make('li', '', ...el.childNodes);
        item.id = `mp-note-${number}`;
        for (const node of item.querySelectorAll('[data-line]')) node.removeAttribute('data-line');
        if (refs) {
          const back = make('a', 'mp-note-back', '↩');
          back.setAttribute('href', `#mp-ref-${number}`);
          const last = item.lastElementChild;
          (last?.tagName === 'P' ? last : item).append(' ', back);
        }
        list.append(item);
        el.remove();
      }
      root.append(make('section', 'mp-footnotes', list));
      changed = true;
    }
    if (resume) {
      for (const date of root.querySelectorAll('h2 > .mp-date, h3 > .mp-date, h4 > .mp-date')) {
        const title = make('span', 'mp-entry-title');
        while (date.previousSibling) title.prepend(date.previousSibling);
        date.before(title);
        date.parentElement.classList.add('mp-entry');
      }
      if (resume.photo) {
        root.prepend(photoFrame());
        resolveURLs(root);
      }
      changed = true;
    }
    if (front && !resume) {
      const box = make('div', 'mp-front');
      if (front.rows) {
        for (const { key, values } of front.rows) box.append(make('span', 'mp-front-key', key), make('span', 'mp-front-value', values.join('、')));
      } else {
        box.classList.add('mp-front-raw');
        box.textContent = front.text;
      }
      root.prepend(box);
      changed = true;
    }
    return changed;
  }

  function collectBlocks() {
    blocks = Array.from($content().querySelectorAll('[data-line]'), (el) => ({ el, line: Number(el.dataset.line) }));
    lastAnchorBlock = 0;
    orderedBlockLines = blocks.every((b, i) => !i || b.line >= blocks[i - 1].line);
  }

  let enhancing = Promise.resolve();
  async function enhancePreview() {
    const generation = ++previewGeneration;
    const stale = () => generation !== previewGeneration || editable;
    if (editable) return;
    if (decorate($content(), blank ? null : frontMatter(markdown))) {
      enhanced = true;
      collectBlocks();
    }
    const plain = !enhanced;
    await enhance($content(), stale, () => { enhanced = true; });
    if (!stale() && enhanced && (plain || $content().querySelector('.mp-math, .mp-diagram'))) {
      layoutResume();
      settle();
    }
    if (!stale() && enhanced) {
      find.index = null;
      if (find.q) runFind(find.q, true, false);
    }
  }

  let diagramSerial = 0;
  async function enhance(root, stale, changed) {
    const diagrams = Array.from(root.querySelectorAll('.code-block')).filter(el =>
      el.querySelector('.code-lang')?.textContent === 'mermaid');
    // 原始 HTML 里的文字没有经过 Markdown 解析，单独找出公式
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    const nodes = [];
    while (walker.nextNode()) {
      const parent = walker.currentNode.parentElement;
      if (walker.currentNode.data.includes('$') && parent.closest('.mp-raw')
        && !parent.closest('pre,code,script,style,textarea,option,noscript,.mp-math')) nodes.push(walker.currentNode);
    }
    for (const node of nodes) {
      const fragment = document.createDocumentFragment();
      let start = 0;
      for (let i = node.data.indexOf('$'); i >= 0; i = node.data.indexOf('$', i)) {
        const raw = literalAt(node.data, i);
        if (raw) {
          const span = document.createElement('span');
          span.className = 'mp-math';
          span.textContent = raw;
          fragment.append(node.data.slice(start, i), span);
          start = i + raw.length;
        }
        i += raw.length || 1;
      }
      if (start) {
        fragment.append(node.data.slice(start));
        node.replaceWith(fragment);
      }
    }
    const formulas = root.querySelectorAll('.mp-math');
    if (formulas.length) {
      if (!document.querySelector('link[href="math/katex.min.css"]')) {
        const link = document.createElement('link');
        link.rel = 'stylesheet';
        link.href = 'math/katex.min.css';
        document.head.appendChild(link);
      }
      await loadScript('katex.min.js');
      if (stale()) return;
      changed();
      for (const span of formulas) {
        const tex = span.textContent;
        const displayMode = tex.startsWith('$$');
        katex.render(displayMode ? tex.slice(2, -2) : tex.slice(1, -1), span, {
          displayMode, throwOnError: false, trust: false, maxSize: 20, maxExpand: 500
        });
      }
    }
    if (diagrams.length) {
      await loadScript('mermaid.min.js');
      if (stale()) return;
      mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', maxTextSize: 50000, suppressErrorRendering: true });
      for (const element of diagrams) {
        const code = element.querySelector('pre code')?.textContent || '';
        if (!code || code.length > 50000 || /%%\{|^\s*---/.test(code)) continue;
        try {
          const { svg } = await mermaid.render('mpDiagram' + ++diagramSerial, code);
          if (stale()) return;
          changed();
          const graphic = document.createElement('div');
          graphic.className = 'mp-diagram';
          graphic.innerHTML = svg;
          graphic.querySelectorAll('script, foreignObject script, image, a').forEach(node => node.remove());
          element.replaceChildren(graphic);
        } catch { /* Keep source for unsupported or invalid diagrams. */ }
      }
    }
  }

  function render(src, base, edit, revision) {
    const wasResume = !!resume;
    resume = readResume(String(src || ''));
    const canReuse = !enhanced && !editedSinceRender && !observer?.takeRecords().length && baseHref === (base || '') && wasResume === !!resume;
    stopObserving();
    baseHref = base || '';
    anchor = shiftLine(anchor, markdown, String(src || ''));
    markdown = String(src || '');
    if (renderRevision !== revision) {
      editSequence = 0;
      undoStack.length = redoStack.length = 0;
    }
    renderRevision = revision;
    typedURLs.clear();
    editedSinceRender = false;
    rejected = false;
    pendingBlock = null;
    changedStructure = false;
    source = null;
    editTail?.remove();
    editTail = null;
    const text = stripFrontMatter(markdown);
    blank = !text.trim();
    const root = $content();
    resetSearchPaint();
    find.index = null;
    renderBlocks(root, text, canReuse, !!edit);
    collectBlocks();
    taskBoxes = root.querySelectorAll('.task-item input[type="checkbox"]');
    enhanced = !edit && extended;
    fitImages(root);
    applyMode(!!edit);
    enhancing = enhancePreview().catch(() => {});
    applyResume();
    layoutResume();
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
    const rebuilt = enhanced || editedSinceRender || mixedHTML;
    if (rebuilt) {
      render(markdown, baseHref, edit, renderRevision);
    } else {
      applyMode(edit);
      enhancing = enhancePreview().catch(() => {});
      layoutResume();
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

  // 锚点规则与 GitHub 一致：「安装 & 配置」是 安装--配置。早期版本会合并连字符，旧链接仍能跳转
  function anchorTarget(id) {
    const plain = (s) => s.replace(/-+/g, '-');
    return document.getElementById(id) || document.getElementsByName(id)[0]
      || Array.from($content().querySelectorAll('h1, h2, h3, h4, h5, h6')).find((h) => plain(h.id) === plain(id));
  }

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
      const target = id ? anchorTarget(id) : null;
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
  const FIND_SKIP = '.code-copy, .code-lang, .katex-mathml, style, script';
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
  let removed = new WeakSet();
  let drafts = new WeakMap(); // 改过的原始块：当前源码与对应的规范写法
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
  const ctx = { table: false, paste: false, place: null, literals: [], marks: [], pasted: '' };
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
    unpick();
  }

  function applyMode(edit) {
    editable = edit;
    const root = $content();
    document.body.classList.toggle('mp-editing', edit);
    updateFocus();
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
      const lines = sourceLines(markdown);
      // 列表的行范围可能含尾部空行，空行归入两块之间
      const blocks = renderedBlocks.map(({ el, html, range: [start, end, next] }) =>
        ({ el, html, start, end: start + trimBlank(lines.slice(start, end)).length, next }));
      // 引用链接定义不产生任何节点，行号落在相邻两块之间
      const gaps = blocks.filter((b) => lines.slice(b.end, b.next).some((l) => l.trim()));
      source = { lines, blocks, gaps, byEl: new Map(blocks.map((b) => [b.el, b])), loneCR: lines.some((l) => l.endsWith(LONE_CR)),
        trailingNewline: !markdown || markdown.endsWith('\n') };
      dirty = new WeakSet();
      removed = new WeakSet();
      drafts = new WeakMap();
      originalImageBlocks = new WeakMap();
      lastEditedBlock = null;
      pendingBlock = null;
      changedStructure = false;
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
    if (!editable) return;
    updateEditingHint();
    if (pendingBlock || changedStructure) scheduleEmit();
  });

  function onMutations(records) {
    invalidateFindIndex();
    const root = $content();
    for (const r of records) {
      if (r.target === root) {
        changedStructure = true;
        r.removedNodes.forEach((n) => removed.add(n));
        r.addedNodes.forEach((n) => { removed.delete(n); dirty.add(n); });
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
    scheduleLayout();
  }

  function scheduleEmit() {
    clearTimeout(emitTimer);
    emitTimer = 0;
    // 组字中的拼音不写进文稿，选定文字后再一起写回
    if (!composing) emitTimer = setTimeout(emit, 80);
  }

  function flushEdits() {
    const pending = observer?.takeRecords();
    if (pending?.length) onMutations(pending);
    if (emitTimer || pendingBlock || changedStructure) {
      clearTimeout(emitTimer);
      emit();
    }
  }

  document.addEventListener('focusout', (event) => {
    if (editable && $content().contains(event.target) && !$content().contains(event.relatedTarget)) flushEdits();
  });

  // 按下 ⌘ 就写回刚输入的文字，紧接着的 ⌘S、⌘W、⌘Q 不会漏掉它们
  document.addEventListener('keydown', (event) => {
    if (event.key === 'Meta' && editable && !composing) flushEdits();
  });

  const undoStack = [], redoStack = [];
  function replay(back) {
    if (!editable || composing) return;
    flushEdits();
    if (rejected) return;
    const entry = (back ? undoStack : redoStack).pop();
    if (!entry) return;
    (back ? redoStack : undoStack).push(entry);
    entry.time = -Infinity;
    const { offset, removed, inserted } = entry;
    const length = (back ? inserted : removed).length;
    const replacement = back ? removed : inserted;
    const baseLength = markdown.length;
    const next = markdown.slice(0, offset) + replacement + markdown.slice(offset + length);
    render(next, baseHref, true, renderRevision);
    post({ type: 'edited', revision: renderRevision, sequence: ++editSequence, baseLength, offset, length, replacement });
    caretAtSource(offset + replacement.length);
    reportState();
  }
  // 写回前自检：没有改过的块和引用定义必须原样留在结果里
  function keepsUntouched(after) {
    let pos = 0;
    for (const b of source.blocks) {
      if (dirty.has(b.el) || removed.has(b.el)) continue;
      const text = trimBlank(source.lines.slice(b.start, b.end)).join('\n');
      pos = after.indexOf(text, pos);
      if (pos < 0) return false;
      pos += text.length;
    }
    return source.gaps.every((b) => source.lines.slice(b.end, b.next).every((line) => after.includes(line.trim())));
  }

  // 自检不通过：停止编辑，保留页面上的内容，由用户决定拷贝还是还原
  let rejected = false;
  function rejectEdit() {
    rejected = true;
    $content().setAttribute('contenteditable', 'false');
    hideToolbar();
    unpick();
    const draft = blockUnits($content()).filter((u) => !u.el || dirty.has(u.el) || !source.byEl.has(u.el))
      .map(unitMd).filter((text) => text.trim()).join('\n\n');
    post({ type: 'editRejected', draft });
  }
  function discardEdit() {
    if (!rejected) return;
    render(markdown, baseHref, true, renderRevision);
  }

  // 把光标放到源码位置对应的文字处：在这一块的源码里插入记号，重新解析后看它落在哪个字符前
  function caretAtSource(offset) {
    const head = markdown.slice(0, offset);
    const line = sourceLines(markdown[offset] === '\n' ? head.replace(/\r$/, '') : head).length - 1; // 不从 CRLF 中间断开
    const block = source.blocks.findLast((b) => b.start <= line) || source.blocks[0];
    if (!block) return caretAt($content().firstElementChild || $content(), true);
    const before = source.lines.slice(0, block.start).reduce((n, text) => n + restoreCR(`${text}\n`).length, 0);
    const text = restoreCR(source.lines.slice(block.start, block.end).join('\n'));
    const at = Math.max(0, Math.min(offset - before, text.length));
    const box = document.createElement('template');
    plainCode = true;
    try {
      box.innerHTML = md.render(`${text.slice(0, at)}\uFDD2${text.slice(at)}`, { editable: true, edit: true, references: { ...references } });
      fillRaw(box.content);
    } finally {
      plainCode = false;
    }
    const shown = box.content.firstElementChild?.textContent ?? '';
    const found = shown.indexOf('\uFDD2');
    if (found >= 0 && shown.replace('\uFDD2', '') === block.el.textContent) restoreCaret(block.el, found);
    else caretAt(block.el, true);
  }

  function emit() {
    emitTimer = 0;
    if (rejected) return;
    const block = changedStructure ? null : pendingBlock;
    pendingBlock = null;
    changedStructure = false;
    let offset = 0;
    let before = markdown;
    const baseLength = markdown.length;
    let after;
    // 连续编辑同一个非空块时，外围空行和相邻原始块的拼接方式已经确定。
    if (block && lastEditedBlock?.el === block && block.parentNode === $content() && !originalImageBlocks.has(block) && !besideList(block)) {
      const lines = blockSource(block).split('\n');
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
      after = serializeDoc(source.loneCR ? null : block); // 有单独 CR 时每次都整篇拼接
      if (!keepsUntouched(after)) {
        rejectEdit();
        return;
      }
      after = restoreCR(after);
    }
    if (before === after) return;
    const patch = textChange(before, after);
    patch.offset += offset;
    updateOutline();
    recordUndo(patch.offset, markdown.slice(patch.offset, patch.offset + patch.length), patch.replacement);
    redoStack.length = 0;
    reportState();
    markdown = fullDocument ? after :
      markdown.slice(0, patch.offset) + patch.replacement + markdown.slice(patch.offset + patch.length);
    post({ type: 'edited', revision: renderRevision, sequence: ++editSequence, baseLength, ...patch });
  }

  // 一口气输入或删除的文字合并成一步撤销
  function recordUndo(offset, removed, inserted) {
    const time = performance.now();
    const last = undoStack[undoStack.length - 1];
    if (last && time - last.time < 1000 && !redoStack.length && !(last.removed + last.inserted + removed + inserted).includes('\n')) {
      if (!removed && !last.removed && offset === last.offset + last.inserted.length) {
        last.inserted += inserted;
        last.time = time;
        return;
      }
      if (!inserted && !last.inserted && offset + removed.length === last.offset) {
        Object.assign(last, { offset, removed: removed + last.removed, time });
        return;
      }
    }
    undoStack.push({ offset, removed, inserted, time });
    if (undoStack.length > 100) undoStack.shift();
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

  const trimBlank = (lines) => {
    let end = lines.length;
    while (end && !lines[end - 1].trim()) end--;
    return lines.slice(0, end);
  };

  // markdown-it 把单独的 CR 也当作换行，分行时要和它一致。这样的行末加一个记号，拼回去时还原，其他换行不受影响
  const LONE_CR = '\r\v';
  const sourceLines = (text) => (text.includes('\r') ? text.replace(/\r(?!\n)/g, `${LONE_CR}\n`) : text).split('\n');
  // CR 后面新出现的空行也用 CR，否则两者会连成一个 CRLF
  const restoreCR = (text) => (source.loneCR ? text.replace(/\r\v\n?(\n*)/g, (_, blank) => '\r'.repeat(1 + blank.length)) : text);

  // 取消缩进后 WebKit 会把列表项直接留在外层，写回时按无序列表处理
  const listKind = (el) => ({ UL: 'UL', LI: 'UL', OL: 'OL' }[el?.tagName]);
  // 写回时不产生内容的空块
  const isHollow = (el) => !el.textContent.trim() && !/^(?:HR|PRE|TABLE|IMG)$/.test(el.tagName) && !el.matches('.mp-raw, .code-block, .table-wrap')
    && !el.querySelector('li, input, hr, img, pre, table, .mp-raw');
  function besideList(el) {
    if (!listKind(el)) return false;
    return ['previousElementSibling', 'nextElementSibling'].some((side) => {
      let near = el[side];
      while (near && isHollow(near)) near = near[side];
      return listKind(near) === listKind(el);
    });
  }
  // 编辑后两个同类列表挨在一起，标记也一样时重新解析会合并成一个：后一个换用另一种标记
  function splitLists(above, piece) {
    const items = (body) => md.parse(body.join('\n'), { edit: true }).filter((t) => t.type === 'list_item_open' && t.level === 1);
    const last = items(above).pop();
    const own = items(piece.body);
    if (!last || !own.length || last.markup !== own[0].markup) return;
    const swap = { '-': '*', '*': '-', '+': '-', '.': ')', ')': '.' }[own[0].markup];
    piece.body = [...piece.body];
    for (const { map: [row] } of own) piece.body[row] = piece.body[row].replace(/^(\s*\d*)[-*+.)]/, (_, lead) => lead + swap);
    dirty.add(piece.el);
    if (piece.block) drafts.set(piece.el, { text: piece.body.join('\n'), plain: blockMd(piece.el) });
  }

  function serializeDoc(track) {
    const { lines, blocks, gaps } = source;
    const first = blocks.length ? blocks[0].start : lines.length;
    // 首块之前的 front matter、引用定义等当作一个没有改动的块
    const head = { start: 0, end: trimBlank(lines.slice(0, first)).length, next: first };
    const pieces = head.end ? [{ block: head, body: lines.slice(0, head.end) }] : [];
    for (const unit of blockUnits($content())) {
      const block = unit.el && source.byEl.get(unit.el);
      if (originalImageBlocks.has(unit.el) && dirty.has(unit.el) && blockMd(unit.el) === originalImageBlocks.get(unit.el)) dirty.delete(unit.el);
      const body = trimBlank(block && !dirty.has(unit.el) ? lines.slice(block.start, block.end)
        : (block ? blockSource(unit.el) : unitMd(unit)).split('\n'));
      if (!body.length) continue;
      const above = pieces[pieces.length - 1];
      const piece = { el: unit.el, block, body };
      if (listKind(unit.el) && listKind(above?.el) === listKind(unit.el)) {
        // 原本就相邻的两个列表，没有改过或由引用定义隔开时不动
        const adjoined = block && above.block?.next === block.start;
        const apart = adjoined && ((!dirty.has(unit.el) && !dirty.has(above.el)) || lines.slice(above.block.end, block.start).some((l) => l.trim()));
        if (!apart) splitLists(above.body, piece);
      }
      pieces.push(piece);
    }
    const out = [];
    const append = (rows) => { for (const row of rows) out.push(row); };
    let gap = 0;
    let offset = 0;
    for (let i = 0; i < pieces.length; i++) {
      const { el, block, body } = pieces[i];
      const prev = pieces[i - 1]?.block;
      if (prev && block && prev.next === block.start) {
        // 原本相邻的两块之间原样保留空行和引用定义
        append(lines.slice(prev.end, prev.next));
      } else {
        if (i) out.push('');
        // 相邻块被删除或插入了新块：引用定义仍留在原来的先后位置
        for (; block && gap < gaps.length && gaps[gap].next <= block.start; gap++) {
          append(trimBlank(lines.slice(gaps[gap].end, gaps[gap].next)).filter((l) => l.trim()));
          out.push('');
        }
      }
      while (block && gap < gaps.length && gaps[gap].next <= block.start) gap++;
      if (track && track === el && dirty.has(el) && !originalImageBlocks.has(track)) {
        for (const line of out) offset += line.length + 1;
        lastEditedBlock = { el: track, offset, text: body.join('\n') };
      }
      append(body);
    }
    const last = pieces[pieces.length - 1]?.block;
    if (last && last.next === lines.length && blocks[blocks.length - 1] === last) {
      append(lines.slice(last.end));
      return out.join('\n');
    }
    for (; gap < gaps.length; gap++) {
      if (out.length) out.push('');
      append(lines.slice(gaps[gap].end, gaps[gap].next).filter((l) => l.trim()));
    }
    return out.join('\n') + (out.length && source.trailingNewline ? '\n' : '');
  }

  // 改过的原始块：只把改动搬到原来的源码上，其余写法（列表符号、缩进、表格空格、转义）保持不变
  function blockSource(el) {
    const block = source.byEl.get(el);
    if (!block) return blockMd(el);
    // 表格两侧输入的内容另成段落，表格本身照旧只搬改动
    const table = el.classList.contains('table-wrap') ? el.querySelector(':scope > table') : null;
    const now = table ? tableMd(table) : blockMd(el);
    let draft = drafts.get(el);
    if (!draft) draft = { text: trimBlank(source.lines.slice(block.start, block.end)).join('\n'), plain: plainMd(block.html, el) };
    const text = draft.plain === now ? draft.text : transplant(draft.text, draft.plain, now, el);
    drafts.set(el, { text, plain: now });
    return table ? blockUnits(el).map((u) => (u.el === table ? text : unitMd(u))).filter((part) => part.trim()).join('\n\n') : text;
  }

  // 一段 HTML（恰好一个块）的规范写法。列表换用哪种标记取决于它在文档中的邻居
  function plainMd(html, place) {
    const box = document.createElement('template');
    box.innerHTML = html;
    if (box.content.childElementCount !== 1) return null;
    ctx.place = place;
    try {
      return trimBlank(blockMd(box.content.firstElementChild).split('\n')).join('\n');
    } finally {
      ctx.place = null;
    }
  }
  function normalized(text, place) {
    plainCode = true;
    try {
      const env = { editable: true, edit: true, references: { ...references } };
      return plainMd(md.render(restoreCR(text), env), place);
    } finally {
      plainCode = false;
    }
  }

  // 行首的引用符、缩进、列表标记和任务框
  const LINE_LEAD = /^[\s>]*(?:(?:[-*+]|\d{1,9}[.)])[ \t]+)*(?:\[[ xX]\][ \t]+)?/;
  function transplant(text, from, to, place) {
    if (text === from || from === null) return to;
    const change = textChange(from, to);
    const S = text.split('\n');
    const F = from.split('\n');
    const T = to.split('\n');
    const locate = (offset) => {
      let row = 0;
      while (offset > F[row].length) offset -= F[row++].length + 1;
      return { row, col: offset };
    };
    const a = locate(change.offset);
    const b = locate(change.offset + change.length);
    let target;
    // 空代码块只有首尾两行围栏，收尾的那行不能被替换掉，否则后文会并进代码块
    const closing = S.length > 1 && place?.classList.contains('code-block') && /^\s*(?:`{3,}|~{3,})\s*$/.test(S[S.length - 1]) ? `\n${S[S.length - 1]}` : '';
    // 重新解析后内容必须与编辑结果一致，搬动位置不对的方案都会被排除
    const same = (value) => {
      if (!value.endsWith(closing)) return false;
      const plain = normalized(value, place);
      if (plain === null) return false;
      if (plain === to) return true;
      if (target === undefined) target = normalized(to, place);
      return plain === target;
    };
    const rowStart = (row) => S.slice(0, row).reduce((n, line) => n + line.length + 1, 0);
    const lineEnd = (line) => /(?:\r\v?)?$/.exec(line)[0]; // 分行后留在行末的 CR
    const map = ({ row, col }, shift, fromEnd) => {
      const f = F[row];
      const line = S[row + shift];
      if (line === undefined) return -1;
      const tail = f.length - col;
      const width = line.length - lineEnd(line).length;
      const head = f.slice(0, col) === line.slice(0, col) ? rowStart(row + shift) + col : -1;
      const end = tail <= width && f.slice(col) === line.slice(width - tail, width) ? rowStart(row + shift) + width - tail : -1;
      return fromEnd ? (end >= 0 ? end : head) : (head >= 0 ? head : end);
    };
    // 行数不同（松散列表、缩进代码等）时，按去掉行首标记后的文字找对应行
    const content = (line) => line.replace(LINE_LEAD, '').trim();
    const shifts = new Set([0, S.length - F.length, -1]);
    if (S.length !== F.length) S.forEach((line, i) => { if (shifts.size < 12 && content(line) === content(F[a.row])) shifts.add(i - a.row); });
    // 直接搬动改动的字符
    const byText = (shift) => {
      const start = map(a, shift, false);
      const end = change.length ? map(b, shift, true) : start;
      return start >= 0 && end >= start ? text.slice(0, start) + change.replacement + text.slice(end) : null;
    };
    // 前后都有不同写法时，按改动处两侧的文字在同一行里定位
    const byContext = (shift) => {
      const f = F[a.row];
      const line = S[a.row + shift];
      for (let size = a.row === b.row && line !== undefined ? 32 : 0; size; size >>= 1) {
        const left = f.slice(Math.max(0, a.col - size), a.col);
        const near = left + f.slice(a.col, b.col + size);
        const at = line.indexOf(near);
        if (!near || at < 0 || at !== line.lastIndexOf(near)) continue;
        const start = rowStart(a.row + shift) + at + left.length;
        return text.slice(0, start) + change.replacement + text.slice(start + change.length);
      }
      return null;
    };
    // 只替换改动的行，沿用原来的行首
    const byLine = (shift) => {
      if (S[a.row + shift] === undefined || S[b.row + shift] === undefined) return null;
      const lead = (line = '') => LINE_LEAD.exec(line)[0];
      // 每项都写 1. 的列表继续写 1.
      const own = lead(S[a.row + shift]);
      const sameNumber = /\d/.test(own) && own === lead(S[a.row + shift - 1]);
      const shape = (mark) => (sameNumber ? mark.replace(/\d+/, '1') : mark);
      const rows = T.slice(a.row, T.length - (F.length - 1 - b.row)).map((line, i) => {
        const row = Math.min(a.row + i, b.row);
        return (shape(lead(line)) === shape(lead(F[row])) ? lead(S[row + shift]) + line.slice(lead(line).length) : line) + lineEnd(S[row + shift]);
      });
      return [...S.slice(0, a.row + shift), ...rows, ...S.slice(b.row + shift + 1)].join('\n');
    };
    const ways = change.replacement.includes('\n') ? [byLine, byText] : [byText, byContext, byLine];
    for (const shift of shifts) {
      for (const way of ways) {
        const value = way(shift);
        if (value !== null && same(value)) return value;
      }
    }
    return to;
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
      if (ctx.paste && n.nodeType === 1 && !BLOCK_TAGS.has(n.tagName) && n.tagName !== 'A'
        && n.querySelector('p, div, h1, h2, h3, h4, h5, h6, ul, ol, blockquote, pre, table, hr')) {
        // 行内标签包着整块内容（如 Google 文档最外层的 <b>）：当作容器展开
        flush();
        units.push(...blockUnits(n));
      } else if (n.nodeType === 1 && BLOCK_TAGS.has(n.tagName)) {
        flush();
        units.push({ el: n });
      } else if (n.nodeType === 1 || n.nodeType === 3 || (n.nodeType === 8 && !ctx.paste)) {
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
      // 标题本身就是粗体，粘贴时不再重复标记
      if (ctx.paste) ctx.marks = ['**'];
      const inner = inlineMd(el);
      ctx.marks = [];
      const text = release(inner.replace(/\\?\s*\n\s*/g, ' ').trim().replace(/(\s)(#+)$/, '$1\\$2'));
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
          const lang = label ? label.textContent.trim() : '';
          // 改语言只替换信息串的第一个词
          const info = lang && el.dataset.mpInfo ? el.dataset.mpInfo.replace(/^\S+/, (word) => (word.toLowerCase() === lang ? word : lang)) : lang;
          return pre ? codeMd(pre, info, codeBlockText(el)) : '';
        }
        // 光标可以停在表格两侧，在那里输入的文字和表格在同一层；回车分出来的一层里没有表格
        if (el.classList.contains('table-wrap')) return blocksMd(el);
        if (el.classList.contains('mp-raw')) return (el.dataset.raw || '').replace(/\n+$/, '');
      // falls through
      default:
        return blockUnits(el).some((u) => u.el) ? blocksMd(el) : paragraphMd(el.childNodes);
    }
  }

  function paragraphMd(nodes) {
    // 行首的注释会开始一个 HTML 块，连同这一行的正文都不再解析：把它留在上一行末尾
    const text = inlines(nodes).replace(/(\\?\n)((?:\uFDD0(\d+)\uFDD1)+)/g,
      (m, newline, marks, i) => (ctx.literals[i].startsWith('<!--') ? marks + newline : m));
    return release(escapeLineStarts(text).replace(/^[ \t\n]+|[ \t\n]+$/g, ''));
  }

  // 需要逐字写回的原文先用占位符代替，避免被换行整理和行首转义改动
  function literal(text) {
    ctx.literals.push(ctx.table ? text.replace(/(?<!\\)\|/g, '\\|') : text);
    return `\uFDD0${ctx.literals.length - 1}\uFDD1`;
  }
  function release(text) {
    // 脚注等方括号后面紧跟的 ( 会变成链接
    const out = text.replace(/\uFDD0(\d+)\uFDD1(\(?)/g, (_, i, paren) => ctx.literals[i] + (paren && ctx.literals[i][0] === '[' ? '\\(' : paren));
    ctx.literals.length = 0;
    return out;
  }

  // 用 Markdown 标记表示的行内格式。保留原写法的 HTML 标签不算
  const INLINE_MARKS = { STRONG: '**', B: '**', EM: '*', I: '*', DEL: '~~', S: '~~', STRIKE: '~~', CODE: '`' };
  const markOf = (n) => (n.nodeType === 1 && !n.hasAttribute('data-mp-tag') && (!ctx.paste || n.tagName === 'CODE') ? INLINE_MARKS[n.tagName] : undefined);
  // 已经在同一种格式里：粗体里粘贴的粗体不再加一层标记
  function marked(n, mark) {
    for (let p = n.parentElement; p && !BLOCK_TAGS.has(p.tagName); p = p.parentElement) if (markOf(p) === mark) return true;
    return false;
  }

  function inlineMd(el) { return inlines(el.childNodes); }
  function inlines(nodes) {
    const list = Array.from(nodes).filter((n) => n.nodeType !== 3 || n.data);
    let text = '';
    for (let i = 0, end; i < list.length; i = end) {
      // 紧挨着的同类格式合成一段，`甲``乙` 和 **甲****乙** 重新解析后会露出标记
      const mark = markOf(list[i]);
      for (end = i + 1; mark && end < list.length && markOf(list[end]) === mark;) end++;
      const run = list.slice(i, end);
      if (run.length === 1) text += inl(run[0]);
      else if (mark === '`') text += codeSpan(run.map((n) => n.textContent).join(''));
      else {
        const inner = inlines(run.flatMap((n) => Array.from(n.childNodes)));
        text += marked(run[0], mark) ? inner : wrapMd(run[0], mark, inner, run[run.length - 1]);
      }
    }
    // 粘贴来的相邻同类片段合并，**重****点** 无法识别
    return ctx.paste ? text.replace(/(?<![\\*])\*{4}(?!\*)|(?<![\\~])~{4}(?!~)/g, '') : text;
  }

  function inl(n) {
    // 链接前紧挨着的感叹号会把链接变成图片
    if (n.nodeType === 3) return escapeText(n.data).replace(/!$/, n.nextSibling?.nodeName === 'A' ? '\\!' : '!');
    if (n.nodeType === 8 && !ctx.paste) return literal(`<!--${n.data}-->`);
    if (n.nodeType !== 1 || SKIP_TAGS.has(n.tagName)) return '';
    if (ctx.paste) {
      if (/^(B|STRONG|I|EM|DEL|S|STRIKE|SPAN|FONT)$/.test(n.tagName)) return pastedMd(n);
    } else {
      const raw = n.getAttribute('data-mp-raw');
      if (raw !== null && n.tagName === 'SPAN') return rawText(n, raw);
      // WebKit 取消格式时可能把 <b> 换成带同样属性的 <span>，标签名对不上就不再沿用原写法
      const tag = n.getAttribute('data-mp-tag');
      if (tag && HTML_TAG.exec(tag)?.[2].toLowerCase() === n.tagName.toLowerCase()) {
        if (VOID_TAGS.has(n.tagName.toLowerCase())) return literal(tag);
        return `${literal(tag)}${inlineMd(n)}${literal(`</${HTML_TAG.exec(tag)[2]}>`)}`;
      }
    }
    switch (n.tagName) {
      case 'BR':
        if (isTrailingBr(n)) return '';
        if (ctx.table) return '<br>';
        // Markdown 的硬换行渲染为 <br> 加一个换行，不能再补一个。紧跟网址时改用两个空格，反斜杠会被当成网址的一部分
        return (n.previousSibling?.nodeName === 'A' ? literal('  ') : '\\')
          + (n.nextSibling?.textContent.startsWith('\n') ? '' : '\n');
      case 'STRONG': case 'B': case 'EM': case 'I': case 'DEL': case 'S': case 'STRIKE': {
        const mark = INLINE_MARKS[n.tagName];
        return marked(n, mark) ? inlineMd(n) : wrapMd(n, mark);
      }
      case 'CODE': return codeSpan(n.textContent);
      case 'A': return linkMd(n);
      case 'IMG': return imageMd(n);
      case 'INPUT': return '';
      case 'MARK':
        if (n.classList.contains('mp-find')) return inlineMd(n);
        break;
      case 'SPAN': case 'FONT': return inlineMd(n);
      default:
        if (BLOCK_TAGS.has(n.tagName)) return inlineMd(n);
    }
    return ctx.paste ? inlineMd(n) : rawTag(n);
  }

  // 元素里的文字，<br> 算一个换行（Markdown 渲染的 <br> 后面已经带有换行）
  function lineText(node) {
    if (node.nodeType === 3) return node.data;
    if (node.nodeName === 'BR') return node.nextSibling?.textContent.startsWith('\n') ? '' : '\n';
    return Array.from(node.childNodes, lineText).join('');
  }

  // 按源码显示的片段：没改过就写回原文，紧挨着输入的文字照常处理
  function rawText(el, raw) {
    const text = lineText(el);
    // 日期改过也保留前面的竖线。在标题末尾回车时 WebKit 会把这个片段带进新段落，那里按普通文字处理
    const bar = el.getAttribute('data-mp-bar');
    if (bar !== null) {
      if (!el.closest('h2, h3, h4') || !text.trim()) return inlineMd(el);
      return literal(bar) + (bar + text === raw ? literal(text) : escapeText(text));
    }
    const shown = el.getAttribute('data-mp-text') ?? raw;
    // 紧挨着数字或 $ 的公式不再是公式，按普通文字处理
    const isolated = raw[0] !== '$' || (!/[\d$]/.test(outerChar(el, true)) && outerChar(el, false) !== '$');
    if (text === shown || literalAt(text, 0) === text) return isolated ? literal(text === shown ? raw : text) : escapePlain(text);
    if (text.startsWith(shown) && !(raw[0] === '$' && /[\d$]/.test(text[shown.length]))) return literal(raw) + escapeText(text.slice(shown.length));
    if (text.endsWith(shown)) return escapeText(text.slice(0, -shown.length)) + literal(raw);
    return HTML_TAG.test(text) ? literal(text) : inlineMd(el);
  }

  // 段尾的 <br>（WebKit 会连着放两个）只用来撑开空行，写成 Markdown 会留下一个反斜杠
  function isTrailingBr(br) {
    let n = br;
    for (;;) {
      while (!n.nextSibling && n.parentElement && !BLOCK_TAGS.has(n.parentElement.tagName) && !/^T[DH]$/.test(n.parentElement.tagName)) n = n.parentElement;
      n = n.nextSibling;
      if (!n || BLOCK_TAGS.has(n.tagName)) return true;
      if (n.nodeType === 3 ? n.data.trim() : n.nodeType === 1 && n.tagName !== 'BR') return false;
    }
  }

  function rawTag(el) {
    const name = el.tagName.toLowerCase();
    const attrs = Array.from(el.attributes)
      .filter((a) => !/^(data-mp-|data-line|data-end|data-next|contenteditable$|spellcheck$)/.test(a.name))
      .map((a) => ` ${a.name}="${escapeHtml(el.getAttribute(`data-mp-${a.name}`) || a.value)}"`).join('');
    if (/^(img|br|hr|input|wbr)$/.test(name)) return literal(`<${name}${attrs}>`);
    return `${literal(`<${name}${attrs}>`)}${inlineMd(el)}${literal(`</${name}>`)}`;
  }

  // 紧挨在标记外侧的字符
  function outerChar(el, after) {
    let n = el;
    const side = after ? 'nextSibling' : 'previousSibling';
    while (!n[side] && n.parentElement && !BLOCK_TAGS.has(n.parentElement.tagName) && !/^T[DH]$/.test(n.parentElement.tagName)) n = n.parentElement;
    const text = Array.from(n[side]?.textContent || '');
    return (after ? text[0] : text.pop()) || '';
  }

  // 可以移到标记外面的标点，不含 Markdown 自身会用到的符号
  const EDGE_START = /^(?:(?![\\*_~()<>&#;|![\]`])[\p{P}\s])+/u;
  const EDGE_END = /(?:(?![\\*_~()<>&#;|![\]`])[\p{P}\s])+$/u;
  function wrapMd(el, mark, inner = inlineMd(el), last = el) {
    if (!inner.trim()) return inner;
    let [, before, core, after] = /^((?:\\\n|\s)*)([\s\S]*?)((?:\\\n|\s)*)$/.exec(inner);
    // 标点收尾又紧跟文字时，标准 CommonMark 不认这对标记：把标点移到外面，其他工具也能正常显示
    const isWord = (char) => char && !/[\s\p{P}\p{S}]/u.test(char);
    const lead = !before && isWord(outerChar(el, false)) ? EDGE_START.exec(core)?.[0] || '' : '';
    const tail = !after && isWord(outerChar(last, true)) ? EDGE_END.exec(core)?.[0] || '' : '';
    if (lead.length + tail.length < core.length) {
      core = core.slice(lead.length, core.length - tail.length);
      before += lead;
      after = tail + after;
    }
    return `${before}${mark}${core}${mark}${after}`;
  }

  // 外部富文本常用样式表示粗体等格式，Google 文档还会用 <b style="font-weight:normal"> 包住全文
  function pastedMd(n) {
    const { fontWeight: weight, fontStyle, textDecoration = '', textDecorationLine = '' } = n.style;
    // 整段内容同一个样式时是来源页面的外观，不当成强调
    const styled = n.textContent.trim() !== ctx.pasted;
    const bold = weight ? (weight === 'bold' || weight === 'bolder' || Number(weight) >= 600) && (styled || n.tagName !== 'SPAN') : /^(B|STRONG)$/.test(n.tagName);
    const italic = fontStyle && styled ? /italic|oblique/.test(fontStyle) : /^(I|EM)$/.test(n.tagName);
    const strike = (styled && /line-through/.test(textDecoration + textDecorationLine)) || /^(DEL|S|STRIKE)$/.test(n.tagName);
    const marks = [italic && '*', bold && '**', strike && '~~'].filter((mark) => mark && !ctx.marks.includes(mark));
    ctx.marks.push(...marks);
    const inner = inlineMd(n);
    ctx.marks.length -= marks.length;
    return marks.reduce((text, mark) => wrapMd(n, mark, text), inner);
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
    // 带其他属性的链接只能用 HTML 表达
    if (!ctx.paste && Array.from(a.attributes).some((x) => !/^(href|title|data-mp-.*)$/.test(x.name))) return rawTag(a);
    // 自动识别的网址原样输出，<网址> 保留尖括号
    if (href && !a.querySelector('*')) {
      const bare = text === href || `http://${text}` === href || `mailto:${text}` === href ? text
        : text === md.normalizeLinkText(href) ? typedURL(href) : '';
      // 后面紧跟的文字会被算进网址时，用尖括号隔开
      const next = (a.nextSibling?.textContent || '').slice(0, 200);
      const joined = /^\S/.test(next) && !/^www\./i.test(bare) && md.linkify.match(bare + next)?.[0].raw !== bare;
      if (bare) return literal(joined || a.getAttribute('data-mp-auto') === 'autolink' ? `<${bare}>` : bare);
    }
    return `[${inlineMd(a)}](${destMd(typedURL(href))}${titleMd(a)})`;
  }

  function imageMd(img) {
    const extra = Array.from(img.attributes).some((a) => !/^(src|alt|title|data-mp-.*)$/.test(a.name));
    if (extra && !ctx.paste) return rawTag(img);
    // 在 MarkPeak 里拷贝的图片，粘贴后保留大小、角度和绕排
    const own = ctx.paste && img.getAttribute('data-mp-tag');
    if (own && /^<img\b[^<>]*>$/i.test(own)) return literal(own);
    const src = img.getAttribute('data-mp-src') || img.getAttribute('src') || '';
    const alt = (img.getAttribute('alt') || '').replace(/[[\]\\|&*_`~<>!\x00-\x1f]/g, (c) => `&#${c.charCodeAt(0)};`);
    return `![${alt}](${destMd(typedURL(src))}${titleMd(img)})`;
  }

  function escapeText(s) {
    let out = '';
    let from = 0;
    for (let i = 0; i < s.length; i++) {
      const raw = s[i] === '$' || s[i] === '[' ? literalAt(s, i) : '';
      if (!raw) continue;
      out += escapePlain(s.slice(from, i)) + literal(raw);
      from = i + raw.length;
      i = from - 1;
    }
    return out + escapePlain(s.slice(from));
  }

  // 只转义会产生歧义的字符：C:\dir、a < b、~/path 保持原样
  function escapePlain(s) {
    let t = s.replace(/\u00a0/g, ' ')
      .replace(/[\\`*[\]<~]/g, (c, i, str) => {
        const next = str[i + 1] ?? '\n';
        if (c === '\\' ? !/[!-/:-@[-`{-~\n]/.test(next) : c === '<' ? !/[a-z/!?\n]/i.test(next) : c === '~' && str.split('~').length === 2 && next !== '\n') return c;
        return `\\${c}`;
      })
      .replace(/_/g, (m, i, str) => (/[\p{L}\p{N}]/u.test(str[i - 1] || '') && /[\p{L}\p{N}]/u.test(str[i + 1] || '') ? '_' : '\\_'))
      .replace(/&(?=#?[a-z0-9]+;)/gi, '&amp;');
    if (ctx.table) t = t.replace(/\|/g, '\\|');
    return t;
  }

  // 行首可能被误认为块语法的字符转义
  function escapeLineStarts(s) {
    return s.split('\n').map((line) => {
      const t = line.replace(/^[ \t]+|[ \t]+$/g, '');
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

  // WebKit 可能把代码块拆成几个 <pre>（如拖入多行文字），每个接着上一个的下一行
  const codeBlockText = (box) => Array.from(box.querySelectorAll('pre'), (pre) => codeText(pre).replace(/\n$/, '')).join('\n');

  function codeMd(pre, lang, text = codeText(pre).replace(/\n$/, '')) {
    if (!lang) {
      const code = pre.querySelector('code');
      const m = code && /language-([\w+#.-]+)/.exec(code.className);
      if (m) lang = m[1];
    }
    // 反引号围栏的信息串里不能有反引号
    const mark = lang?.includes('`') ? '~' : '`';
    const longest = Math.max(2, ...(text.match(mark === '~' ? /^[ \t]*~{3,}/gm : /^[ \t]*`{3,}/gm) || []).map((r) => r.trim().length));
    const fence = mark.repeat(longest + 1);
    return `${fence}${lang || ''}\n${text}\n${fence}`;
  }

  // 列表的各项，以及要挂到上一项下面的子列表
  function listEntries(list, entries = []) {
    let stray = null;
    for (const child of list.childNodes) {
      if (/^(LI|UL|OL)$/.test(child.nodeName)) {
        stray = null;
        // 开头的子列表没有上一项可以挂靠，与这一层并列
        if (child.nodeName === 'LI' || entries.length) entries.push(child); else listEntries(child, entries);
      } else if (child.nodeType === 1 || (child.nodeType === 3 && child.data.trim())) {
        // WebKit 偶尔把内容直接放在列表里，当作单独一项
        if (!stray) entries.push(stray = document.createElement('li'));
        stray.append(child.cloneNode(true));
      }
    }
    return entries.filter((el) => el.parentNode || blocksMd(el).trim());
  }

  function listMd(list) {
    const ordered = list.tagName === 'OL';
    let n = ordered ? Number(list.getAttribute('start') || 1) : 0;
    // 紧挨着的同类列表换用另一种标记，否则重新解析时会合并成一个列表
    let alt = false;
    const place = ctx.place && list.parentNode?.nodeType === 11 ? ctx.place : list;
    for (let p = place.previousElementSibling; p; p = p.previousElementSibling) {
      if (isHollow(p)) continue;
      // 列表里直接套着的列表，前面的列表项是它的上一项，不是另一个列表
      if ((listKind(place.parentElement) ? p.tagName : listKind(p)) !== list.tagName) break;
      alt = !alt;
    }
    const entries = listEntries(list);
    const loose = entries.some((li) => li.tagName === 'LI' && li.querySelector(':scope > p:not(.mp-math-block)'));
    const items = [];
    for (const child of entries) {
      if (child.tagName === 'LI') {
        items.push(liMd(child, ordered ? `${n++}${alt ? ')' : '.'} ` : (alt ? '* ' : '- '), loose));
      } else {
        // 缩进命令产生的 ul > ul，挂到上一项下面
        const last = items[items.length - 1];
        const pad = ' '.repeat(last.indent);
        const nested = listMd(child);
        last.text += `${EMPTY_ITEM.test(last.text) ? '\n' : afterText(nested)}${nested.split('\n').map((l) => (l ? pad + l : l)).join('\n')}`;
      }
    }
    return items.map((it) => it.text).join(loose ? '\n\n' : '\n');
  }

  // 空的列表项不能紧跟在文字下面：- 会把上一行变成标题，1. 会并进上一行。中间空一行
  const EMPTY_ITEM = /^(?:[-*+]|\d{1,9}[.)])(?:\n|$)/;
  const afterText = (md) => (EMPTY_ITEM.test(md) ? '\n\n' : '\n');

  function liMd(li, marker, loose) {
    const box = li.querySelector(':scope > input[type="checkbox"], :scope > p:first-child > input[type="checkbox"]');
    const task = box ? (box.checked ? '[x] ' : '[ ] ') : '';
    const units = blockUnits(li).map((unit) => ({ text: unitMd(unit), list: !!listKind(unit.el) })).filter(({ text }) => text.trim());
    const pad = ' '.repeat(marker.length);
    const indented = (text) => text.split('\n').map((l) => (l ? pad + l : l)).join('\n');
    let text = `${marker}${task}`.trimEnd();
    units.forEach((unit, i) => {
      if (i) text += (loose ? '\n\n' : afterText(unit.text)) + indented(unit.text);
      // 没有文字、直接是子列表：和任务框写在一行会变成文字，三个空项连成一行是分割线
      else if (unit.list && (task || /^(?:(?:-\s*){3,}|(?:\*\s*){3,})$/.test(marker + unit.text.split('\n')[0]))) text += (task ? afterText(unit.text) : '\n') + indented(unit.text);
      else text = `${marker}${task}${indented(unit.text).slice(pad.length)}`;
    });
    return { text, indent: marker.length };
  }

  function tableMd(table) {
    const rows = Array.from(table.rows);
    if (!rows.length) return '';
    const prev = ctx.table;
    ctx.table = true;
    const cells = rows.map((r) => Array.from(r.cells).map((c) => release(inlineMd(c).replace(/\s*\n\s*/g, ' ').trim())));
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
    ctx.pasted = doc.body.textContent.trim();
    ctx.marks = [];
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
  // 日期靠右浮动，WebKit 会把它当成独立的块来拆分。在标题末尾或日期里回车，直接在标题下方另起一段
  function leaveEntryTitle() {
    const date = selClosest('h2, h3, h4')?.querySelector(':scope > .mp-date');
    const sel = getSelection();
    if (!date || !sel.isCollapsed) return false;
    if (!date.contains(sel.anchorNode)) {
      const rest = document.createRange();
      rest.setStart(sel.anchorNode, sel.anchorOffset);
      rest.setEndBefore(date);
      if (rest.toString().trim()) return false;
    }
    const paragraph = emptyP();
    date.parentElement.after(paragraph);
    caretAt(paragraph);
    return true;
  }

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

  // 任务列表里回车：新的一项也是未完成的任务；空任务上回车则结束列表
  const TASK_BOX = ':scope > input[type="checkbox"], :scope > p:first-child > input[type="checkbox"]';
  function continueTask() {
    const li = selClosest('li');
    const list = li?.parentElement;
    if (!li?.querySelector(TASK_BOX) || li.querySelector(':scope > p')) return false;
    if (!li.textContent.trim() && !li.querySelector('img')) {
      toggleList(list.tagName.toLowerCase()); // 去掉勾选框
      toggleList(list.tagName.toLowerCase()); // 变回段落
      return true;
    }
    exec('insertParagraph');
    for (const item of [li, selClosest('li')]) {
      if (!item || item.parentElement !== list || item.querySelector(TASK_BOX)) continue;
      const box = document.createElement('input');
      box.type = 'checkbox';
      item.prepend(box);
      item.classList.add('task-item');
      if (item === selClosest('li')) {
        const range = document.createRange();
        range.setStartAfter(box);
        range.collapse(true);
        selectRange(range);
      }
    }
    return true;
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

  // 在代码块里插入多行文字。insertText 遇到换行会拆开代码块，insertHTML 超过 65536 个字符会丢掉开头的空白，所以直接放入文本节点
  function insertLines(text) {
    const sel = window.getSelection();
    // 选区全在代码块里时自己删，execCommand 删光内容会连代码块一起去掉
    if (selClosest('pre').contains(sel.getRangeAt(0).commonAncestorContainer)) sel.getRangeAt(0).deleteContents();
    else exec('delete');
    const pre = selClosest('pre');
    if (!pre) { exec('insertText', text); return; }
    const node = document.createTextNode(text);
    const range = sel.getRangeAt(0);
    // 光标在收尾的换行之后时写在它前面，和平常输入一样
    let end = pre;
    while (end.lastChild) end = end.lastChild;
    if (end.nodeType === 3 && end.data.endsWith('\n') && range.comparePoint(end, end.data.length) <= 0) {
      range.setStart(end, end.data.length - 1);
      range.collapse(true);
    }
    range.insertNode(node);
    sel.collapse(node, text.length);
    // 直接改 DOM 不会自动滚动到光标
    range.setStart(node, text.length - 1);
    range.setEnd(node, text.length);
    const { top, bottom } = range.getBoundingClientRect();
    if (top < 0 || bottom > window.innerHeight - 24) window.scrollBy(0, bottom - window.innerHeight / 2);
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
        // 紧跟着的子列表失去了上一项，与其余各项并列
        while (/^[UO]L$/.test(tail.firstElementChild?.tagName)) tail.firstElementChild.replaceWith(...tail.firstElementChild.childNodes);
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

  // WebKit 会把选区里的代码块和表格拆进标题或引用。选区跨到它们时改成：标题和正文只套用到段落，引用则整块放进去。
  // 不需要特殊处理时返回 false
  function formatAroundSolid(tag) {
    const sel = window.getSelection();
    const root = $content();
    const range = sel.getRangeAt(0);
    const cell = selClosest('td, th');
    if (cell?.contains(range.commonAncestorContainer)) return false;
    const solid = Array.from(root.querySelectorAll('pre, table')).some((el) => range.intersectsNode(el.closest('.table-wrap') || el));
    if (!solid) return false;
    const { anchorNode, anchorOffset, focusNode, focusOffset } = sel;
    const moved = new Map();
    if (tag === 'blockquote') {
      const blocks = Array.from(root.childNodes).filter((n) => n !== editTail && range.intersectsNode(n));
      const quote = document.createElement(tag);
      blocks[0].before(quote);
      quote.append(...blocks);
    } else {
      const blocks = Array.from(root.querySelectorAll('p, h1, h2, h3, h4, h5, h6'))
        .filter((el) => range.intersectsNode(el) && !el.closest('li, td, th, .mp-raw') && (el.textContent.trim() || el.querySelector('img')));
      for (const el of blocks) {
        const next = document.createElement(tag);
        next.append(...el.childNodes);
        el.replaceWith(next);
        moved.set(el, next);
      }
    }
    sel.setBaseAndExtent(moved.get(anchorNode) ?? anchorNode, anchorOffset, moved.get(focusNode) ?? focusNode, focusOffset);
    return true;
  }

  function toggleQuote() {
    const q = selClosest('blockquote');
    if (!q) {
      if (!formatAroundSolid('blockquote')) exec('formatBlock', 'blockquote');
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
      const ps = (wrap === pre ? codeText(pre).replace(/\n$/, '') : codeBlockText(wrap)).split('\n').map((l) => {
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
    const cb = makeCodeBlock(simple ? tops.map(lineText).join('\n') : '', '');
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
        const tag = cmd !== 'p' && h && h.tagName.toLowerCase() === cmd ? 'p' : cmd;
        if (!formatAroundSolid(tag)) exec('formatBlock', tag);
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
      a.removeAttribute('data-mp-tag');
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

  // 勾选任务只改源码里的方括号，同一列表的其他内容不重新生成
  function checkInSource(box) {
    const top = topOf(box);
    const line = Number(box.closest('li')?.dataset.line);
    if (!source.byEl.has(top) || !Number.isInteger(line)) return false;
    flushEdits();
    if (rejected || dirty.has(top)) return false;
    const next = source.lines[line]?.replace(/^(.*?(?:[-*+]|\d{1,9}[.)])[ \t]+)\[[ xX]\]/, `$1[${box.checked ? 'x' : ' '}]`);
    if (next === undefined || next === source.lines[line]) return false;
    quiet(() => box.toggleAttribute('checked', box.checked));
    source.lines[line] = next;
    const block = source.byEl.get(top);
    drafts.set(top, { text: trimBlank(source.lines.slice(block.start, block.end)).join('\n'), plain: blockMd(top) });
    changedStructure = editedSinceRender = true;
    emit();
    return true;
  }

  function onEditClick(e) {
    const root = $content();
    if (!root.contains(e.target)) return;
    const box = e.target.closest('input[type="checkbox"]');
    if (box) {
      if (!checkInSource(box)) box.toggleAttribute('checked', box.checked);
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
        const target = anchorTarget(safeDecode(href.slice(1)));
        if (target) target.scrollIntoView({ behavior: 'smooth', block: 'start' });
      } else {
        post({ type: 'openLink', href: a.href });
      }
    }
  }

  // 列表的第一项没有上一项可以挂靠，不能再缩进
  function canIndent() {
    const { startContainer: node } = window.getSelection().getRangeAt(0);
    return !!(node.nodeType === 1 ? node : node.parentElement).closest('li')?.previousElementSibling;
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
      } else if (!e.shiftKey && leaveEntryTitle()) {
        e.preventDefault();
      } else if (!e.shiftKey && (shortcutOnEnter() || continueTask())) {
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
        if (e.shiftKey || canIndent()) exec(e.shiftKey ? 'outdent' : 'indent');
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
      if (/[\r\n]/.test(text)) insertLines(text.replace(/\r\n?/g, '\n'));
      else exec('insertText', text);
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
    const env = { edit: true, paste: true };
    box.innerHTML = single ? md.renderInline(src.trim(), env) : md.render(src, env);
    fillRaw(box);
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
      b.dataset.tip = t[2];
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
    if (!editable || mouseDown || picked) return hideToolbar();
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

  // ---------- 图片与形象照：点选后直接调整大小、角度和位置 ----------
  // 图片宽度写在 width 属性，角度写在 style，居中和靠右用外层的 <p align>，其他 Markdown 工具也能显示。
  // 没有调整过的图片仍写成 ![]()
  const IMG_TAG = /<img\b[^<>]*>/gi;
  const TAG_ATTR = /(\s+)([^\s"'<>/=]+)(?:\s*=\s*("[^"]*"|'[^']*'|[^\s"'=<>`]+))?/g;
  const TURN = /rotate\(\s*(-?[\d.]+)deg\s*\)/i;
  // 只包着一张图片、标签成对的 HTML：返回外层标签、标签名和链接
  function soloHtml(raw = '') {
    const found = /^\s*(?:(<(p|div)\b[^<>]*>)\s*)?(<a\b[^<>]*>)?\s*<img\b[^<>]*>\s*(<\/a>)?\s*(?:<\/(p|div)>)?\s*$/i.exec(raw);
    return found && !found[3] === !found[4] && (found[2] || '').toLowerCase() === (found[5] || '').toLowerCase() ? found : null;
  }
  const clamp = (value, low, high) => Math.min(high, Math.max(low, value));
  const wholeTurn = (angle) => { const turn = ((Math.round(angle) + 180) % 360 + 360) % 360 - 180; return turn === -180 ? 180 : turn; };
  const turnOf = (img) => parseFloat(TURN.exec(img.getAttribute('style') || '')?.[1]) || 0;

  function elementOf(html) {
    const box = document.createElement('template');
    box.innerHTML = html;
    return box.content.firstElementChild;
  }
  // 只改指定的属性，其余写法和引号不变。值为 null 时删除
  function withAttrs(tag, changes) {
    const [, head, body, end] = /^(<[\w-]+)([\s\S]*?)(\s*\/?>)$/.exec(tag);
    const left = new Map(Object.entries(changes));
    let text = body.replace(TAG_ATTR, (part, space, name) => {
      const key = name.toLowerCase();
      if (!(key in changes)) return part;
      const value = left.get(key) ?? null;
      left.delete(key);
      return value === null ? '' : `${space}${name}="${escapeHtml(value)}"`;
    });
    for (const [name, value] of left) if (value !== null) text += ` ${name}="${escapeHtml(value)}"`;
    return head + text + end;
  }
  const hasOnly = (tag, names) => Array.from(elementOf(tag).attributes).every((a) => names.includes(a.name));
  const isPlainImage = (tag) => hasOnly(tag, ['src', 'alt', 'title']);

  // 图片在源码里的标签。原始 HTML 里标签和图片对不上时返回 null，不提供调整
  function tagOf(img) {
    const raw = img.closest('.mp-raw');
    if (raw) {
      const tags = raw.dataset.raw.match(IMG_TAG) || [];
      const all = Array.from(raw.querySelectorAll('img'));
      return tags.length === all.length ? tags[all.indexOf(img)] : null;
    }
    const tag = img.getAttribute('data-mp-tag');
    if (tag) return /^<img\b[^<>]*>$/i.test(tag) ? tag : null;
    const encoded = img.getAttribute('data-mp-src') || img.getAttribute('src') || '';
    const typed = typedURL(encoded);
    const title = img.getAttribute('title');
    return `<img src="${escapeHtml(/[\s%]/.test(typed) ? encoded : typed)}" alt="${escapeHtml(img.getAttribute('alt') || '')}"${title ? ` title="${escapeHtml(title)}"` : ''}>`;
  }

  // 旋转只改变画面，不改变占位。按转动后的外框补上边距，不压住前后的文字；太宽时整体缩小。
  // 全部用相对正文宽度的算式，窗口、纸张和导出页的宽度不同时都成立
  function fitImage(img) {
    const turn = turnOf(img);
    if (!turn || img.closest('.mp-photo') || !img.naturalWidth) return;
    const ratio = img.naturalHeight / img.naturalWidth;
    const cos = Math.abs(Math.cos(turn * Math.PI / 180));
    const sin = Math.abs(Math.sin(turn * Math.PI / 180));
    const wide = cos + ratio * sin;
    const limit = Math.min(100, 100 / wide);
    const attr = (img.getAttribute('width') || '').trim();
    const percent = attr.endsWith('%') ? Math.min(limit, parseFloat(attr)) : 0;
    const pixels = parseFloat(attr) || img.naturalWidth;
    const margin = (share) => (percent ? `${(share * percent).toFixed(3)}%`
      : `${share < 0 ? 'max' : 'min'}(${(share * pixels).toFixed(2)}px, ${(share * limit).toFixed(3)}%)`);
    img.style.maxWidth = `${limit.toFixed(3)}%`;
    img.style.setProperty('--turn-w', wide.toFixed(4));
    img.style.setProperty('--turn-x', margin((wide - 1) / 2));
    img.style.setProperty('--turn-y', margin((sin + ratio * cos - ratio) / 2));
  }
  const fitImages = (root) => root.querySelectorAll('img[style*="rotate"]').forEach(fitImage);

  // 离开页面单独渲染的正文，等图片尺寸就绪再计算。图片都已在页面上显示过，通常立即完成
  async function settleImages(root) {
    const waiting = Array.from(root.querySelectorAll('img[style*="rotate"], .mp-photo img')).filter((img) => !img.complete);
    const loaded = waiting.map((img) => new Promise((done) => { img.addEventListener('load', done); img.addEventListener('error', done); }));
    await Promise.race([Promise.all(loaded), new Promise((done) => setTimeout(done, 3000))]);
    fitImages(root);
    root.querySelectorAll('.mp-photo img').forEach(fitPhoto);
  }

  const carrierOf = (img) => (img.parentElement.tagName === 'A' && img.parentElement.childNodes.length === 1 ? img.parentElement : img);
  const isEmptyNode = (n) => n.nodeName === 'BR' || (n.nodeType === 3 && !n.data.trim());
  // 正文或引用里的段落，可以整段换成图片块
  const isFreeParagraph = (el) => el?.tagName === 'P' && (el.parentElement === $content() || el.parentElement?.tagName === 'BLOCKQUOTE');
  // 独占一段的图片：对齐作用于整段
  function soloBlock(img) {
    const raw = img.closest('.mp-raw');
    if (raw) return soloHtml(raw.dataset.raw) ? raw : null;
    const carrier = carrierOf(img);
    const paragraph = carrier.parentElement;
    return isFreeParagraph(paragraph) && Array.from(paragraph.childNodes).every((n) => n === carrier || isEmptyNode(n)) ? paragraph : null;
  }
  const canAlign = (img) => !!soloBlock(img) || (!img.closest('.mp-raw') && isFreeParagraph(carrierOf(img).parentElement));
  function alignOf(img) {
    const own = (elementOf(tagOf(img)).getAttribute('align') || '').toLowerCase();
    if (own === 'left' || own === 'right') return `wrap-${own}`;
    const open = soloHtml(img.closest('.mp-raw')?.dataset.raw)?.[1];
    const wrap = open && elementOf(open);
    const place = wrap && (wrap.style.textAlign || wrap.getAttribute('align') || '').toLowerCase();
    return place === 'center' || place === 'right' ? place : soloBlock(img) ? 'left' : 'inline';
  }

  // 图片块的源码
  function composeImage(img, tag, place) {
    const [, open, name, link] = soloHtml(img.closest('.mp-raw')?.dataset.raw) || [];
    const parent = carrierOf(img);
    const anchor = link || (parent !== img && !img.closest('.mp-raw')
      ? parent.getAttribute('data-mp-tag') || `<a href="${escapeHtml(typedURL(parent.getAttribute('data-mp-href') || parent.getAttribute('href') || ''))}"${parent.title ? ` title="${escapeHtml(parent.title)}"` : ''}>` : '');
    const inner = anchor ? `${anchor}${tag}</a>` : tag;
    const aligned = place === 'center' || place === 'right';
    if (open && (aligned || !hasOnly(open, ['align']))) return `${withAttrs(open, { align: aligned ? place : 'left' })}${inner}</${name}>`;
    if (aligned) return `<p align="${place}">${inner}</p>`;
    if (!isPlainImage(tag) || (anchor && !hasOnly(anchor, ['href', 'title']))) return inner;
    const image = imageMd(elementOf(tag));
    const target = anchor && elementOf(anchor);
    return target ? `[${image}](${destMd(target.getAttribute('href') || '')}${titleMd(target)})` : image;
  }
  function blockFrom(text) {
    const box = document.createElement('template');
    box.innerHTML = md.render(text, { editable: true, edit: true });
    fillRaw(box.content);
    resolveURLs(box.content);
    const el = box.content.firstElementChild;
    for (const name of ['data-line', 'data-end', 'data-next']) el.removeAttribute(name);
    return el;
  }

  function writeTag(img, tag) {
    const raw = img.closest('.mp-raw');
    if (raw) {
      let index = Array.from(raw.querySelectorAll('img')).indexOf(img);
      raw.dataset.raw = raw.dataset.raw.replace(IMG_TAG, (old) => (index-- === 0 ? tag : old));
    } else if (isPlainImage(tag)) {
      img.removeAttribute('data-mp-tag');
    } else {
      img.setAttribute('data-mp-tag', tag);
      // 单独占一行的标签会开始一个 HTML 块，后面的文字不再解析。段首图片后的换行改成空格，显示不变
      let before = img.previousSibling;
      while (before && isEmptyNode(before)) before = before.previousSibling;
      const next = img.nextSibling;
      if (!before && next?.nodeType === 3 && /^\s*\n/.test(next.data)) next.data = next.data.replace(/^\s*\n\s*/, ' ');
    }
    showTag(img, tag);
    onMutations([{ target: img.parentNode, removedNodes: [], addedNodes: [] }]);
  }
  function showTag(img, tag) {
    const model = elementOf(tag);
    for (const name of ['width', 'height', 'align', 'style']) {
      if (model.hasAttribute(name)) img.setAttribute(name, model.getAttribute(name)); else img.removeAttribute(name);
    }
    fitImage(img);
  }

  // 把图片从文字中间拿出来单独成段，前后的文字各自留在原处
  function isolate(img, block) {
    const carrier = carrierOf(img);
    const paragraph = carrier.parentElement;
    const rest = document.createElement('p');
    while (carrier.nextSibling) rest.append(carrier.nextSibling);
    carrier.remove();
    const trim = (el, side) => {
      while (el[side] && isEmptyNode(el[side])) el[side].remove();
      if (el[side]?.nodeType === 3) el[side].data = side === 'firstChild' ? el[side].data.trimStart() : el[side].data.trimEnd();
    };
    trim(rest, 'firstChild');
    trim(paragraph, 'lastChild');
    paragraph.after(block);
    if (rest.hasChildNodes()) block.after(rest);
    if (!paragraph.hasChildNodes()) paragraph.remove();
  }

  // 先写回并结束当前的撤销分组：每次调整单独算一步
  function oneStep() {
    flushEdits();
    const last = undoStack[undoStack.length - 1];
    if (last) last.time = -Infinity;
  }
  // width：像素数或百分比，null 为原始大小；turn：角度；align：left、center、right、wrap-left、wrap-right
  function adjustImage(img, { width, turn, align }) {
    oneStep();
    const tag = tagOf(img);
    if (rejected || !tag) return img;
    const changes = {};
    if (width !== undefined) Object.assign(changes, { width: width === null ? null : String(width), height: null });
    if (width !== undefined || turn !== undefined) {
      const kept = (elementOf(tag).getAttribute('style') || '').split(';').map((part) => part.trim()).filter((part) => {
        const name = part.split(':')[0].trim().toLowerCase();
        return part && !(turn !== undefined && /^(transform|rotate)$/.test(name)) && !(width !== undefined && /^(width|height|zoom|max-width)$/.test(name));
      });
      if (turn) kept.push(`transform: rotate(${turn}deg)`);
      changes.style = kept.length ? kept.join('; ') : null;
    }
    if (align !== undefined) changes.align = { 'wrap-left': 'left', 'wrap-right': 'right' }[align] ?? null;
    const next = withAttrs(tag, changes);
    const place = align ?? alignOf(img);
    const solo = soloBlock(img);
    let target = img;
    if (solo && (align !== undefined || solo.tagName === 'P')) {
      const block = blockFrom(composeImage(img, next, place));
      solo.replaceWith(block);
      target = block.querySelector('img');
    } else if (!solo && (place === 'center' || place === 'right')) {
      if (!canAlign(img)) return img;
      const block = blockFrom(composeImage(img, next, place));
      isolate(img, block);
      target = block.querySelector('img');
    } else writeTag(img, next);
    fitImage(target);
    oneStep();
    return target;
  }

  // 图片和其他内容同在一块 HTML 里：只取走这一张。标签独占一行时连同这一行去掉，空行会让 HTML 块提前结束
  function takeFromRaw(img) {
    const raw = img.closest('.mp-raw');
    let index = Array.from(raw.querySelectorAll('img')).indexOf(img);
    const mark = '\uFFFC';
    const rest = raw.dataset.raw.replace(IMG_TAG, (old) => (index-- === 0 ? mark : old))
      .replace(new RegExp(`<a\\b[^<>]*>\\s*${mark}\\s*</a>`, 'i'), mark)
      .replace(new RegExp(`^[ \\t]*${mark}[ \\t]*\\r?\\n`, 'm'), '').replace(mark, '');
    // 剩下的可能不再是 HTML 块，按重新打开后的样子显示
    const box = document.createElement('template');
    box.innerHTML = md.render(rest, { editable: true, edit: true });
    fillRaw(box.content);
    resolveURLs(box.content);
    const nodes = Array.from(box.content.children);
    for (const el of nodes) for (const name of ['data-line', 'data-end', 'data-next']) el.removeAttribute(name);
    const empty = !box.content.textContent.trim() && !box.content.querySelector('img, video, audio, hr, input, svg');
    const inItem = raw.parentElement.tagName === 'LI' && nodes.length === 1 && nodes[0].tagName === 'P';
    raw.replaceWith(...(empty ? [] : inItem ? nodes[0].childNodes : nodes));
    fitImages($content());
  }

  const flowBlocks = () => Array.from($content().children).filter((el) => el !== editTail && !el.classList.contains('mp-photo'));
  // 移到某一块之前，before 为 null 时移到最后。图片总是单独成段
  function moveImage(img, before) {
    oneStep();
    const tag = tagOf(img);
    if (rejected || !tag) return img;
    const root = $content();
    const own = soloBlock(img);
    const top = topOf(img);
    if (own === top && (before === top || before === top.nextElementSibling)) return img;
    // 换成新节点：按新内容写回，不影响原位置前后的引用定义
    const block = own ? own.cloneNode(true) : blockFrom(composeImage(img, tag, 'left'));
    for (const name of ['data-line', 'data-end', 'data-next']) block.removeAttribute(name);
    const raw = !own && img.closest('.mp-raw');
    let hole = own || raw || carrierOf(img);
    const parent = hole.parentElement;
    root.insertBefore(block, before || (editTail?.parentNode === root ? editTail : null));
    if (raw) takeFromRaw(img); else hole.remove();
    // 图片搬走后只剩空壳的段落、引用和列表项一并去掉
    for (hole = parent; hole && hole !== root && !hole.textContent.trim() && !hole.querySelector('img, input, hr, .mp-raw') && !/^T[DHR]$/.test(hole.tagName);) {
      const outer = hole.parentElement;
      hole.remove();
      hole = outer;
    }
    const target = block.querySelector('img');
    fitImage(target);
    oneStep();
    return target;
  }
  function removeImage(img) {
    oneStep();
    const block = soloBlock(img);
    if (block?.parentElement.tagName === 'LI') {
      const item = block.parentElement;
      block.replaceWith(document.createElement('br'));
      caretAt(item, false);
    } else if (block) {
      const paragraph = emptyP();
      block.replaceWith(paragraph);
      caretAt(paragraph, false);
    } else if (img.closest('.mp-raw')) {
      takeFromRaw(img);
    } else {
      const range = document.createRange();
      range.setStartBefore(carrierOf(img));
      carrierOf(img).remove();
      range.collapse(true);
      selectRange(range);
    }
    oneStep();
  }

  // ----- 形象照：相框固定占位，缩放、旋转和取景都在框里进行，正文只避让相框 -----
  const PHOTO_SHAPES = { rect: [7 / 5, '0'], rounded: [7 / 5, '10% / 7.14%'], square: [1, '0'], circle: [1, '50%'] };
  // 照片始终铺满相框，转动后也不露角。单位是相框宽度，room 是还能移动的余量
  function photoCover(ratio, { photoZoom, photoTurn, photoShape }) {
    const tall = PHOTO_SHAPES[photoShape][0];
    const cos = Math.abs(Math.cos(photoTurn * Math.PI / 180));
    const sin = Math.abs(Math.sin(photoTurn * Math.PI / 180));
    const [needX, needY] = [cos + tall * sin, sin + tall * cos];
    const width = Math.max(needX, needY / ratio) * photoZoom;
    return { width, height: width * ratio, roomX: width - needX, roomY: width * ratio - needY };
  }
  function fitPhoto(img) {
    if (!resume || !img.naturalWidth) return;
    const { width, height, roomX, roomY } = photoCover(img.naturalHeight / img.naturalWidth, resume);
    const x = roomX * (0.5 - resume.photoX / 100) / width * 100;
    const y = roomY * (0.5 - resume.photoY / 100) / height * 100;
    img.style.cssText = `position: absolute; left: 50%; top: 50%; width: ${(width * 100).toFixed(3)}%; height: auto; max-width: none; `
      + `transform: translate(-50%, -50%) rotate(${resume.photoTurn}deg) translate(${x.toFixed(3)}%, ${y.toFixed(3)}%);`;
  }
  // 粘贴和 Word 不支持在框里裁切，由原生代码按同样的参数生成一张图
  const photoCrop = () => [resume.photoZoom, resume.photoTurn, resume.photoX, resume.photoY, resume.photoShape].join(',');
  // 编辑时相框放在正文上面的一层，可以直接点选，不进入可编辑内容
  function stagePhoto(css) {
    let stage = document.getElementById('cv-photo');
    if (!css || !resume?.photo || !editable) { stage?.remove(); return; }
    if (!stage) {
      stage = make('div');
      stage.id = 'cv-photo';
      document.body.append(stage);
    }
    const key = `${baseHref}\n${resume.photo}`;
    if (stage.dataset.key !== key) {
      stage.dataset.key = key;
      stage.replaceChildren(photoFrame());
      resolveURLs(stage);
    }
    stage.style.cssText = css;
    stage.classList.toggle('mp-photo-left', resume.photoSide === 'left');
    fitPhoto(stage.querySelector('img'));
  }
  // 拖动过程中只更新画面，松手后再写回
  function tunePhoto(values) {
    if (!resume) return;
    Object.assign(resume, values);
    applyResume();
    layoutResume();
    document.querySelectorAll('.mp-photo img').forEach(fitPhoto);
    placePick();
  }
  const PHOTO_KEYS = {
    photoWidth: (v) => ['photo-width', `${Math.round(v)}mm`],
    photoZoom: (v) => ['photo-zoom', v > 1.004 ? String(Number(v.toFixed(2))) : null],
    photoTurn: (v) => ['photo-rotate', v ? String(v) : null],
    photoShape: (v) => ['photo-shape', v === 'rect' ? null : v],
    photoSide: (v) => ['photo-side', v === 'left' ? v : null],
  };
  function savePhoto(values) {
    if (!resume) return;
    Object.assign(resume, values);
    const changes = {};
    for (const [key, value] of Object.entries(values)) {
      if (PHOTO_KEYS[key]) { const [name, text] = PHOTO_KEYS[key](value); changes[name] = text; }
    }
    if ('photoX' in values || 'photoY' in values) {
      const [x, y] = [Math.round(resume.photoX), Math.round(resume.photoY)];
      changes['photo-position'] = x === 50 && y === 50 ? null : `${x}% ${y}%`;
    }
    const again = isPhoto(picked);
    const scroll = window.scrollY;
    setFront(changes);
    window.scrollTo(0, scroll);
    if (again) pick(document.querySelector('#cv-photo .mp-photo'));
  }
  function setFront(values) {
    const found = /^(---[ \t]*\r?\n)([\s\S]*?)(\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$))/.exec(markdown);
    if (!found) return;
    const lines = found[2].split('\n');
    const end = found[1].endsWith('\r\n') ? '\r' : '';
    for (const [key, value] of Object.entries(values)) {
      const at = lines.findIndex((line) => line.toLowerCase().startsWith(`${key}:`));
      if (value === null) { if (at >= 0) lines.splice(at, 1); }
      else if (at >= 0) lines[at] = `${key}: ${value}${at < lines.length - 1 ? end : ''}`;
      else { lines[lines.length - 1] += end; lines.push(`${key}: ${value}`); }
    }
    if (end) lines[lines.length - 1] = lines[lines.length - 1].replace(/\r$/, '');
    rewriteSource(found[1] + lines.join('\n') + found[3] + markdown.slice(found[0].length));
  }

  // ----- 选中框、工具条和拖动 -----
  let picked = null;
  let pickFrame = null;
  let pickBar = null;
  let pickLabel = null;
  let dropLine = null;
  let dragging = false;
  const isPhoto = (el) => !!el?.classList.contains('mp-photo');
  const icon = (body) => `<svg viewBox="0 0 16 16" width="16" height="16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${body}</svg>`;
  const ICONS = {
    left: icon('<path d="M2 2.5h12M2 13.5h12"/><rect x="2" y="5.2" width="7" height="5.6" rx="1"/>'),
    center: icon('<path d="M2 2.5h12M2 13.5h12"/><rect x="4.5" y="5.2" width="7" height="5.6" rx="1"/>'),
    right: icon('<path d="M2 2.5h12M2 13.5h12"/><rect x="7" y="5.2" width="7" height="5.6" rx="1"/>'),
    'wrap-left': icon('<rect x="2" y="2.5" width="6" height="6" rx="1"/><path d="M10.8 3h3.2M10.8 5.6h3.2M10.8 8.2h3.2M2 11h12M2 13.6h8"/>'),
    'wrap-right': icon('<rect x="8" y="2.5" width="6" height="6" rx="1"/><path d="M2 3h3.2M2 5.6h3.2M2 8.2h3.2M2 11h12M2 13.6h8"/>'),
    ccw: icon('<path d="M3.2 6.2A5.2 5.2 0 1 1 2.8 9"/><path d="M3 2.8v3.6h3.6"/>'),
    cw: icon('<path d="M12.8 6.2A5.2 5.2 0 1 0 13.2 9"/><path d="M13 2.8v3.6H9.4"/>'),
    remove: icon('<path d="M2.8 4.2h10.4M6.2 4V2.6h3.6V4M4.2 4.4l.6 8.4a1 1 0 0 0 1 .9h4.4a1 1 0 0 0 1-.9l.6-8.4M6.7 7v4M9.3 7v4"/>'),
  };
  const TURN_TOOLS = [['ccw', ICONS.ccw, '向左转 90°'], ['angle', null, '旋转角度，按回车确认'], ['cw', ICONS.cw, '向右转 90°']];
  const PICK_TOOLS = {
    image: [['left', ICONS.left, '靠左'], ['center', ICONS.center, '居中'], ['right', ICONS.right, '靠右'], ['wrap-left', ICONS['wrap-left'], '图片在左，文字绕排'],
      ['wrap-right', ICONS['wrap-right'], '图片在右，文字绕排'], null,
      ['width', null, '宽度，可填像素或百分比，按回车确认'], ['25%', '小', '正文宽度的 25%'], ['50%', '中', '正文宽度的 50%'], ['75%', '大', '正文宽度的 75%'], ['100%', '满', '与正文同宽'], null,
      ...TURN_TOOLS, null, ['reset', '还原', '恢复原始大小、角度和位置'], ['remove', ICONS.remove, '删除图片 ⌫']],
    photo: [['label', '缩放'], ['zoom', null, '缩放照片，也可以在照片上滚动'], null, ...TURN_TOOLS, null, ['reset', '还原', '恢复缩放、角度和取景']],
  };

  function ensurePick() {
    if (pickFrame) return;
    pickLabel = make('span', 'mp-pick-label');
    const knob = make('span', 'mp-pick-knob');
    knob.dataset.tip = '拖动旋转，按住 ⇧ 每次 15°';
    pickFrame = make('div', 'mp-pick', knob, ...['nw', 'ne', 'sw', 'se'].map((at) => {
      const handle = make('span', `mp-pick-corner mp-pick-${at}`);
      handle.dataset.at = at;
      return handle;
    }));
    pickBar = make('div', 'mp-toolbar mp-pick-bar');
    pickBar.setAttribute('role', 'toolbar');
    pickFrame.addEventListener('mousedown', (e) => {
      const at = e.target.dataset.at;
      if (e.button || !(at || e.target === knob)) return;
      e.preventDefault();
      if (at) dragCorner(e, at); else dragKnob(e);
    });
    pickBar.addEventListener('mousedown', (e) => { if (e.target.tagName !== 'INPUT') e.preventDefault(); });
    pickBar.addEventListener('click', (e) => { const name = e.target.closest('button')?.dataset.act; if (name) act(name); });
    // 只处理改过的输入，单纯失去焦点不写回
    const enter = (field) => { if (field.value !== field.dataset.shown) act(field.dataset.act, field.value); };
    pickBar.addEventListener('change', (e) => enter(e.target));
    pickBar.addEventListener('input', (e) => { if (e.target.dataset.act === 'zoom') tunePhoto({ photoZoom: e.target.value / 100 }); });
    pickBar.addEventListener('keydown', (e) => {
      e.stopPropagation();
      if (e.key === 'Escape') { e.preventDefault(); syncPick(); focusPicked(); }
      if (e.key === 'Enter' && !e.isComposing) { e.preventDefault(); enter(e.target); focusPicked(); }
      if (/^Arrow(Up|Down)$/.test(e.key) && e.target.type === 'text') {
        e.preventDefault();
        const step = (e.key === 'ArrowUp' ? 1 : -1) * (e.shiftKey ? 10 : 1);
        act(e.target.dataset.act, `${parseFloat(e.target.value) + step}${/%/.test(e.target.value) ? '%' : ''}`);
      }
    });
    document.body.append(pickFrame, pickBar);
    new ResizeObserver(placePick).observe(document.body);
  }
  function buildPickBar(kind) {
    if (pickBar.dataset.kind === kind) return;
    pickBar.dataset.kind = kind;
    pickBar.setAttribute('aria-label', kind === 'photo' ? '形象照' : '图片');
    pickBar.replaceChildren(...PICK_TOOLS[kind].map((tool) => {
      if (!tool) return make('span', 'mp-sep');
      const [name, face, tip] = tool;
      if (name === 'label') return make('span', 'mp-pick-name', face);
      const el = make(face === null ? 'input' : 'button', face === null ? 'mp-pick-field' : 'mp-tool');
      if (face !== null) { el.type = 'button'; el.innerHTML = face; }
      else if (name === 'zoom') Object.assign(el, { type: 'range', min: 100, max: 500, step: 1 });
      else Object.assign(el, { type: 'text', autocomplete: 'off', spellcheck: false });
      el.dataset.act = name;
      el.dataset.tip = tip;
      el.setAttribute('aria-label', tip.split('，')[0]);
      return el;
    }));
  }

  function focusPicked() {
    if (!picked) return;
    $content().focus({ preventScroll: true });
    if (isPhoto(picked)) { getSelection().removeAllRanges(); return; }
    const range = document.createRange();
    range.selectNode(picked.closest('.mp-raw') || carrierOf(picked));
    selectRange(range);
  }
  function pick(el) {
    if (!el || !editable || rejected) return;
    ensurePick();
    picked = el;
    document.body.classList.add('mp-picking');
    buildPickBar(isPhoto(el) ? 'photo' : 'image');
    focusPicked();
    hideToolbar();
    placePick();
    syncPick();
  }
  function unpick() {
    if (!picked) return;
    picked = null;
    document.body.classList.remove('mp-picking');
    pickFrame.classList.remove('show');
    pickBar.classList.remove('show');
    hideTip();
  }

  // 简历的纸面有缩放，屏幕上的距离要换算成排版尺寸
  function paperScale() {
    const root = $content();
    return resume && root.offsetWidth ? root.getBoundingClientRect().width / root.offsetWidth : 1;
  }
  function placePick() {
    if (!picked) return;
    if (!picked.isConnected) { unpick(); return; }
    const rect = picked.getBoundingClientRect();
    const scale = paperScale();
    const size = getComputedStyle(picked);
    const [width, height] = [parseFloat(size.width) * scale, parseFloat(size.height) * scale];
    // 简历模式下 body 是定位的参照，其他时候是整个页面
    const base = getComputedStyle(document.body).position === 'static' ? { left: -window.scrollX, top: -window.scrollY } : document.body.getBoundingClientRect();
    pickFrame.style.width = `${width}px`;
    pickFrame.style.height = `${height}px`;
    pickFrame.style.transform = isPhoto(picked) ? '' : `rotate(${turnOf(picked)}deg)`;
    pickFrame.style.left = `${rect.left + rect.width / 2 - width / 2 - base.left}px`;
    pickFrame.style.top = `${rect.top + rect.height / 2 - height / 2 - base.top}px`;
    pickFrame.classList.add('show');
    pickBar.classList.toggle('show', !dragging);
    if (dragging) return;
    const [w, h, room] = [pickBar.offsetWidth, pickBar.offsetHeight, window.innerHeight];
    const left = clamp(rect.left + rect.width / 2 - w / 2, 8, Math.max(8, window.innerWidth - w - 8));
    let top = rect.bottom + 12;
    if (top + h > room - 8) top = rect.top - h - 40 >= 8 ? rect.top - h - 40 : Math.max(8, room - h - 12);
    // 图片滚出窗口后工具条跟着离开
    if (rect.bottom < 0 || rect.top > room) top = rect.bottom + 12;
    pickBar.style.left = `${left - base.left}px`;
    pickBar.style.top = `${top - base.top}px`;
  }
  function syncPick() {
    if (!picked) return;
    const photo = isPhoto(picked);
    const set = (name, value) => { const el = pickBar.querySelector(`[data-act="${name}"]`); if (el) { el.value = value; el.dataset.shown = el.value; } };
    set('angle', `${photo ? resume.photoTurn : turnOf(picked)}°`);
    if (photo) { set('zoom', Math.round(resume.photoZoom * 100)); return; }
    const attr = picked.getAttribute('width') || '';
    set('width', attr.endsWith('%') ? attr : `${picked.offsetWidth}px`);
    const place = alignOf(picked);
    const free = canAlign(picked);
    for (const button of pickBar.querySelectorAll('button')) {
      const name = button.dataset.act;
      if (/^(left|center|right|wrap-left|wrap-right)$/.test(name)) {
        button.classList.toggle('active', name === place);
        button.setAttribute('aria-pressed', String(name === place));
        const blocked = !free && !name.startsWith('wrap-');
        button.toggleAttribute('data-off', blocked);
        button.dataset.tip = blocked ? '列表、表格和标题里的图片只能绕排' : PICK_TOOLS.image.find((tool) => tool?.[0] === name)[2];
      } else if (name.endsWith('%')) button.classList.toggle('active', name === attr);
    }
  }

  function act(name, value) {
    if (!picked) return;
    if (isPhoto(picked)) {
      if (name === 'zoom') savePhoto({ photoZoom: clamp(value / 100, 1, 5) });
      else if (name === 'ccw' || name === 'cw') savePhoto({ photoTurn: wholeTurn(resume.photoTurn + (name === 'cw' ? 90 : -90)) });
      else if (name === 'angle' && Number.isFinite(parseFloat(value))) savePhoto({ photoTurn: wholeTurn(parseFloat(value)) });
      else if (name === 'reset') savePhoto({ photoZoom: 1, photoTurn: 0, photoX: 50, photoY: 50 });
      syncPick();
      return;
    }
    const img = picked;
    if (name === 'remove') { unpick(); removeImage(img); return; }
    let change = null;
    if (name === 'width') {
      const size = parseFloat(value);
      if (size > 0) change = { width: /%/.test(value) ? `${clamp(Math.round(size), 5, 100)}%` : clamp(Math.round(size), 16, 4000) };
    } else if (name === 'angle') change = Number.isFinite(parseFloat(value)) ? { turn: wholeTurn(parseFloat(value)) } : null;
    else if (name === 'ccw' || name === 'cw') change = { turn: wholeTurn(turnOf(img) + (name === 'cw' ? 90 : -90)) };
    else if (name === 'reset') change = { width: null, turn: 0, ...(soloBlock(img) ? { align: 'left' } : alignOf(img).startsWith('wrap-') ? { align: 'inline' } : {}) };
    else if (name.endsWith('%')) change = { width: name };
    else if (!pickBar.querySelector(`[data-act="${name}"]`).hasAttribute('data-off')) change = { align: alignOf(img) === name && name.startsWith('wrap-') ? (soloBlock(img) ? 'left' : 'inline') : name };
    if (change) pick(adjustImage(img, change)); else syncPick();
  }

  // 拖动时跟踪鼠标，松手完成，按 Esc 取消
  function track(start, move, done) {
    let moved = false;
    let frame = 0;
    let last = start;
    dragging = true;
    hideTip();
    const onMove = (e) => {
      e.preventDefault();
      if (!moved && Math.hypot(e.clientX - start.clientX, e.clientY - start.clientY) < 4) return;
      moved = true;
      last = e;
      frame ||= requestAnimationFrame(() => { frame = 0; move(last); });
    };
    const finish = (completed) => {
      cancelAnimationFrame(frame);
      if (completed && moved) move(last);
      window.removeEventListener('mousemove', onMove, true);
      window.removeEventListener('mouseup', onUp, true);
      window.removeEventListener('keydown', onKey, true);
      window.removeEventListener('blur', onCancel);
      dragging = false;
      pickLabel.remove();
      done(completed && moved, last);
      placePick();
    };
    const onUp = () => finish(true);
    const onCancel = () => finish(false);
    const onKey = (e) => { if (e.key !== 'Escape') return; e.preventDefault(); e.stopImmediatePropagation(); finish(false); };
    window.addEventListener('mousemove', onMove, true);
    window.addEventListener('mouseup', onUp, true);
    window.addEventListener('keydown', onKey, true);
    window.addEventListener('blur', onCancel);
  }
  function showLabel(text, e) {
    if (!pickLabel.isConnected) document.body.append(pickLabel);
    pickLabel.textContent = text;
    pickLabel.style.left = `${e.clientX + 14}px`;
    pickLabel.style.top = `${e.clientY + 16}px`;
  }

  function dragCorner(start, at) {
    const el = picked;
    const photo = isPhoto(el);
    const scale = paperScale();
    const angle = (photo ? 0 : turnOf(el)) * Math.PI / 180;
    const [side, up] = [at.includes('e') ? 1 : -1, at.includes('s') ? 1 : -1];
    const [from, ratio] = [el.offsetWidth, el.offsetHeight / el.offsetWidth];
    const tag = photo ? null : tagOf(el);
    const room = photo ? 0 : (el.closest('td, th') || el.closest('p, li, blockquote, .mp-raw, h1, h2, h3, h4, h5, h6') || $content()).clientWidth;
    const limit = room / (Math.abs(Math.cos(angle)) + ratio * Math.abs(Math.sin(angle)));
    const grow = !photo && alignOf(el) === 'center' ? 2 : 1; // 居中的图片两边一起变
    const before = photo && resume.photoWidth;
    let size = from;
    track(start, (e) => {
      const [dx, dy] = [(e.clientX - start.clientX) / scale, (e.clientY - start.clientY) / scale];
      const across = side * (dx * Math.cos(angle) + dy * Math.sin(angle));
      const down = up * (dy * Math.cos(angle) - dx * Math.sin(angle)) / ratio;
      size = from + (Math.abs(across) > Math.abs(down) ? across : down) * grow;
      if (photo) {
        const width = Math.round(clamp(size * 25.4 / 96, 18, 40));
        tunePhoto({ photoWidth: width });
        showLabel(`${width} 毫米`, e);
        return;
      }
      size = Math.round(clamp(size, 24, Math.max(24, limit)));
      showTag(el, withAttrs(tag, { width: size, height: null, style: elementOf(tag).getAttribute('style')?.replace(/(^|;)\s*(width|height|zoom|max-width)\s*:[^;]*/gi, '$1') ?? null }));
      placePick();
      showLabel(size >= limit - 1 && !angle ? '与正文同宽' : `${size} × ${Math.round(size * ratio)}`, e);
    }, (ok) => {
      if (photo) { if (ok) savePhoto({ photoWidth: resume.photoWidth }); else tunePhoto({ photoWidth: before }); return; }
      showTag(el, tag);
      if (ok) pick(adjustImage(el, { width: size >= limit - 1 && !angle ? '100%' : size }));
    });
  }

  function dragKnob(start) {
    const el = picked;
    const photo = isPhoto(el);
    const rect = el.getBoundingClientRect();
    const [x, y] = [rect.left + rect.width / 2, rect.top + rect.height / 2];
    const at = (e) => Math.atan2(e.clientY - y, e.clientX - x) * 180 / Math.PI;
    const from = photo ? resume.photoTurn : turnOf(el);
    const tag = photo ? null : tagOf(el);
    let turn = from;
    track(start, (e) => {
      turn = from + at(e) - at(start);
      const step = Math.round(turn / 15) * 15;
      // 靠近常用角度时自动对齐
      turn = wholeTurn(e.shiftKey || Math.abs(turn - step) < 2.5 && step % 45 === 0 ? step : turn);
      if (photo) tunePhoto({ photoTurn: turn });
      else {
        const style = (elementOf(tag).getAttribute('style') || '').replace(/(^|;)\s*(transform|rotate)\s*:[^;]*/gi, '$1');
        showTag(el, withAttrs(tag, { style: `${style}; transform: rotate(${turn}deg)` }));
        placePick();
      }
      showLabel(`${turn}°`, e);
    }, (ok) => {
      if (photo) { if (ok) savePhoto({ photoTurn: turn }); else tunePhoto({ photoTurn: from }); return; }
      showTag(el, tag);
      if (ok) pick(adjustImage(el, { turn }));
    });
  }

  // 拖动图片本身：在两块内容之间显示落点
  function dragImage(start) {
    const img = picked;
    let before;
    let ghost = null;
    let scroll = 0;
    const scroller = setInterval(() => { if (scroll) window.scrollBy(0, scroll); }, 16);
    track(start, (e) => {
      if (!ghost) {
        ghost = img.cloneNode(false);
        ghost.removeAttribute('style');
        ghost.className = 'mp-drag';
        dropLine ||= make('div', 'mp-drop');
        document.body.append(ghost, dropLine);
      }
      ghost.style.left = `${e.clientX + 10}px`;
      ghost.style.top = `${e.clientY + 10}px`;
      scroll = e.clientY < 40 ? -12 : e.clientY > window.innerHeight - 40 ? 12 : 0;
      const list = flowBlocks();
      let index = list.findIndex((el) => { const { top, bottom } = el.getBoundingClientRect(); return e.clientY < (top + bottom) / 2; });
      if (index < 0) index = list.length;
      before = list[index] || null;
      const above = list[index - 1]?.getBoundingClientRect();
      const below = before?.getBoundingClientRect();
      const y = above && below ? (above.bottom + below.top) / 2 : below ? below.top - 6 : above.bottom + 6;
      const { left, width } = (before || list[index - 1]).getBoundingClientRect();
      dropLine.style.cssText = `left: ${left}px; top: ${y - 1}px; width: ${width}px;`;
    }, (ok) => {
      clearInterval(scroller);
      ghost?.remove();
      dropLine?.remove();
      if (ok && before !== undefined) pick(moveImage(img, before));
    });
  }
  // 拖动照片：在相框里取景
  function dragPhoto(start) {
    const img = picked.querySelector('img');
    if (!img.naturalWidth) return;
    const width = picked.getBoundingClientRect().width;
    const from = { photoX: resume.photoX, photoY: resume.photoY };
    const { roomX, roomY } = photoCover(img.naturalHeight / img.naturalWidth, resume);
    const angle = resume.photoTurn * Math.PI / 180;
    track(start, (e) => {
      const [dx, dy] = [(e.clientX - start.clientX) / width, (e.clientY - start.clientY) / width];
      const [x, y] = [dx * Math.cos(angle) + dy * Math.sin(angle), dy * Math.cos(angle) - dx * Math.sin(angle)];
      const moved = (value, delta, room) => (room > 0.001 ? clamp(value - delta / room * 100, 0, 100) : value);
      tunePhoto({ photoX: moved(from.photoX, x, roomX), photoY: moved(from.photoY, y, roomY) });
    }, (ok) => { if (ok) savePhoto({ photoX: resume.photoX, photoY: resume.photoY }); else tunePhoto(from); });
  }

  document.addEventListener('mousedown', (e) => {
    if (!editable || e.button !== 0 || pickBar?.contains(e.target) || pickFrame?.contains(e.target)) return;
    const photo = e.target.closest?.('#cv-photo .mp-photo');
    const img = !photo && e.target.tagName === 'IMG' && $content().contains(e.target) && !e.metaKey && tagOf(e.target) ? e.target : null;
    if (picked && pickBar.contains(document.activeElement)) document.activeElement.blur(); // 先写回正在填写的数值
    if (!photo && !img) { unpick(); return; }
    e.preventDefault();
    flushEdits();
    pick(photo || img);
    if (photo) dragPhoto(e); else dragImage(e);
  }, true);
  // WebKit 自带的图片拖放会复制出一份，统一由上面的拖动处理
  document.addEventListener('dragstart', (e) => { if (editable && e.target.tagName === 'IMG') e.preventDefault(); });
  let zoomTimer = 0;
  document.addEventListener('wheel', (e) => {
    if (!isPhoto(picked) || !picked.contains(e.target)) return;
    e.preventDefault();
    tunePhoto({ photoZoom: clamp(resume.photoZoom * Math.exp(-e.deltaY * 0.004), 1, 5) });
    syncPick();
    clearTimeout(zoomTimer);
    zoomTimer = setTimeout(() => { if (resume) savePhoto({ photoZoom: resume.photoZoom }); }, 300);
  }, { passive: false });
  document.addEventListener('scroll', () => { if (picked) requestAnimationFrame(placePick); }, { passive: true });
  window.addEventListener('resize', () => placePick());

  document.addEventListener('keydown', (e) => {
    if (!picked || !editable || dragging || !$content().contains(e.target)) return;
    const handled = () => { e.preventDefault(); e.stopImmediatePropagation(); };
    const el = picked;
    const erase = e.key === 'Backspace' || e.key === 'Delete';
    if (isPhoto(el)) {
      if (e.key === 'Escape') { handled(); unpick(); } else if (!e.metaKey) handled();
      return;
    }
    if (e.metaKey || e.ctrlKey || /^(Meta|Control|Shift|Alt|CapsLock)$/.test(e.key)) return;
    if (erase) { handled(); unpick(); removeImage(el); return; }
    const block = soloBlock(el) || el.closest('.mp-raw');
    if (e.altKey && /^Arrow(Up|Down)$/.test(e.key)) {
      handled();
      const list = flowBlocks();
      const index = list.indexOf(topOf(el));
      if (e.key === 'ArrowUp' ? index > 0 : index < list.length - 1) pick(moveImage(el, e.key === 'ArrowUp' ? list[index - 1] : list[index + 2] || null));
      return;
    }
    unpick();
    const back = e.key === 'ArrowLeft' || e.key === 'ArrowUp';
    const near = block?.classList.contains('mp-raw') && (back ? block.previousElementSibling : block.nextElementSibling);
    const types = e.key.length === 1 || e.keyCode === 229;
    if (!types && !/^(Enter|Escape|Arrow\w+)$/.test(e.key)) return;
    if (e.key === 'Enter' && block) {
      handled();
      const paragraph = emptyP();
      block.after(paragraph);
      caretAt(paragraph, false);
      return;
    }
    if (block?.classList.contains('mp-raw') && !(near && !types)) {
      // HTML 块里不能输入，在它后面另起一段
      const paragraph = emptyP();
      if (back) block.before(paragraph); else block.after(paragraph);
      caretAt(paragraph, false);
    } else if (near) caretAt(near, back);
    else {
      const range = document.createRange();
      if (back) range.setStartBefore(carrierOf(el)); else range.setStartAfter(carrierOf(el));
      range.collapse(true);
      selectRange(range);
    }
    if (!types && e.key !== 'Enter') handled();
  }, true);

  // 拷贝和剪切选中的图片时带上大小、角度和位置
  for (const name of ['copy', 'cut']) {
    document.addEventListener(name, (e) => {
      if (!picked || isPhoto(picked) || !$content().contains(e.target)) return;
      const img = picked;
      const block = soloBlock(img);
      const tag = tagOf(img);
      const text = block?.classList.contains('mp-raw') ? block.dataset.raw.trim() : isPlainImage(tag) ? imageMd(elementOf(tag)) : tag;
      e.preventDefault();
      e.stopImmediatePropagation();
      e.clipboardData.setData('text/plain', text);
      e.clipboardData.setData('text/html', block?.classList.contains('mp-raw') ? block.outerHTML : withAttrs(tag, { src: img.src, 'data-mp-src': img.getAttribute('data-mp-src'), 'data-mp-tag': isPlainImage(tag) ? null : tag }));
      if (name === 'cut') { unpick(); removeImage(img); }
    }, true);
  }

  // ----- 悬停说明：带 data-tip 的控件停留片刻后显示，相邻控件之间移动时立即切换 -----
  let tip = null;
  let tipTimer = 0;
  let tipHidden = 0;
  function hideTip() {
    clearTimeout(tipTimer);
    if (tip?.classList.contains('show')) { tip.classList.remove('show'); tipHidden = performance.now(); }
  }
  function showTip(el) {
    if (!el.isConnected || dragging) return;
    tip ||= make('div', 'mp-tip');
    if (!tip.isConnected) document.body.append(tip);
    tip.textContent = el.dataset.tip;
    const rect = el.getBoundingClientRect();
    tip.style.left = `${clamp(rect.left + rect.width / 2 - tip.offsetWidth / 2, 6, Math.max(6, window.innerWidth - tip.offsetWidth - 6))}px`;
    const below = rect.bottom + 8;
    tip.style.top = `${below + tip.offsetHeight > window.innerHeight - 4 ? rect.top - tip.offsetHeight - 8 : below}px`;
    tip.classList.add('show');
  }
  document.addEventListener('mouseover', (e) => {
    const el = e.target.closest?.('[data-tip]');
    if (el && el.contains(e.relatedTarget)) return;
    hideTip();
    if (el) tipTimer = setTimeout(showTip, performance.now() - tipHidden < 300 ? 0 : 400, el);
  });
  document.addEventListener('mousedown', hideTip, true);
  document.documentElement.addEventListener('mouseleave', hideTip);

  // ---------- 专注与打字机模式 ----------
  let focusMode = false;
  let typewriter = false;
  let byKeyboard = false;
  let focusBlock = null;
  // 只淡化其他段落，用 data-mp- 属性标记当前段落，写回和复制时会忽略
  function updateFocus() {
    const at = editable && focusMode ? topOf(getSelection()?.anchorNode) : null;
    const block = at?.nodeType === 1 ? at : null;
    document.body.classList.toggle('mp-focus', !!block);
    if (block === focusBlock) return;
    focusBlock?.removeAttribute('data-mp-now');
    block?.setAttribute('data-mp-now', '');
    focusBlock = block;
  }
  // 键盘输入和移动光标时保持光标行在窗口中间。鼠标点击不滚动，避免点哪里都跳
  function centerCaret() {
    if (!editable || !typewriter || !byKeyboard) return;
    const sel = getSelection();
    if (!sel.rangeCount || !$content().contains(sel.focusNode)) return;
    const range = document.createRange();
    range.setStart(sel.focusNode, sel.focusOffset);
    let rect = range.getBoundingClientRect();
    if (!rect.height) rect = (sel.focusNode.nodeType === 1 ? sel.focusNode : sel.focusNode.parentElement).getBoundingClientRect();
    const delta = rect.top + Math.min(rect.height, 60) / 2 - window.innerHeight / 2;
    if (Math.abs(delta) > 4) window.scrollBy(0, delta);
  }
  document.addEventListener('keydown', () => { byKeyboard = true; }, true);
  document.addEventListener('mousedown', () => { byKeyboard = false; }, true);
  document.addEventListener('input', () => { byKeyboard = true; centerCaret(); });

  let selectionTimer = 0;
  let selectionSent = '';
  document.addEventListener('selectionchange', () => {
    updateFocus();
    centerCaret();
    clearTimeout(selectionTimer);
    selectionTimer = setTimeout(() => {
      const sel = getSelection();
      const text = sel && !sel.isCollapsed && $content().contains(sel.anchorNode) ? sel.toString() : '';
      if (text === selectionSent) return;
      selectionSent = text;
      post({ type: 'selection', text });
    }, 150);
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
  // 公众号等编辑器只保留内联样式，每套主题都是在默认样式上改几个标签
  const accented = (accent, tint, extra) => ({
    h1: `${HEAD}color:${accent};font-size:1.7em;font-weight:700;margin:1em 0 .9em;text-align:center;`,
    h3: `${HEAD}font-size:1.18em;font-weight:700;margin:1.5em 0 .6em;padding-left:.55em;border-left:4px solid ${accent};`,
    h4: `color:${accent};line-height:1.35;font-size:1.06em;font-weight:700;margin:1.3em 0 .5em;`,
    a: `color:${accent};text-decoration:none;border-bottom:1px solid ${accent};`,
    strong: `font-weight:700;color:${accent};`,
    mark: `background:${tint};padding:0 .2em;border-radius:3px;`,
    blockquote: `margin:1.2em 0;padding:.7em 1em;border-left:4px solid ${accent};background:${tint};color:#3F434D;`,
    code: `font-family:${MONO};font-size:.87em;background:${tint};color:${accent};padding:.15em .4em;border-radius:4px;`,
    th: `border:1px solid #E1DED5;padding:7px 12px;background:${tint};font-weight:600;text-align:left;color:${accent};`,
    ...extra,
  });
  const pill = (accent) => `display:table;color:#FFFFFF;background:${accent};line-height:1.4;font-size:1.25em;font-weight:700;margin:1.8em auto 1em;padding:.25em .9em;border-radius:6px;`;
  const underline = (accent) => `${HEAD}font-size:1.35em;font-weight:700;margin:1.7em 0 .8em;padding-bottom:.35em;border-bottom:2px solid ${accent};`;
  const COPY_THEMES = {
    plain: {},
    blue: accented('#2457C5', '#EEF3FE', { h2: underline('#2457C5') }),
    green: accented('#1E7F4F', '#ECF7F0', { h2: pill('#1E7F4F') }),
    orange: accented('#C2540A', '#FEF3E9', { h2: pill('#C2540A') }),
    ink: accented('#16181E', '#F3F3F1', { h2: `${HEAD}font-size:1.35em;font-weight:700;margin:1.8em 0 .9em;text-align:center;letter-spacing:.06em;`,
      strong: 'font-weight:700;color:#16181E;', p: 'margin:0 0 1.2em;letter-spacing:.02em;' }),
  };
  const CALLOUT_COLORS = { note: ['#2A6FC9', '#EEF4FC'], tip: ['#15803D', '#EDF8F0'], important: ['#7C3AED', '#F4EFFD'],
    warning: ['#B45309', '#FDF5E7'], caution: ['#B91C1C', '#FCEEEE'] };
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
    root.querySelectorAll('.code-copy, .code-lang, .mp-front, .mp-gap').forEach((el) => el.remove());
    root.querySelectorAll('mark.mp-find, .mp-raw').forEach((el) => el.replaceWith(...el.childNodes));
    // 公式只留 MathML：不依赖 KaTeX 样式，也不会把两种排版都显示出来
    root.querySelectorAll('.katex').forEach((el) => el.replaceWith(el.querySelector('math') || el.textContent));
    // 链接、音视频写回原来的相对地址，不带出本机路径。图片要先按绝对地址内嵌
    for (const attr of ['href', 'src', 'poster']) {
      root.querySelectorAll(`[data-mp-${attr}]:not(img)`).forEach((el) => el.setAttribute(attr, el.getAttribute(`data-mp-${attr}`)));
    }
    root.querySelectorAll('*').forEach((el) => {
      for (const a of Array.from(el.attributes)) {
        if (/^(data-line|data-end|data-next|data-raw|data-mp-.*|contenteditable|spellcheck)$/.test(a.name)) el.removeAttribute(a.name);
      }
      if (el.tagName === 'SPAN' && !el.attributes.length) el.replaceWith(...el.childNodes);
    });
    return root;
  }

  // 图表的颜色写在自带的 <style> 里，粘贴时会被去掉，只剩黑块。把算好的样式写到每个图形上
  const SHAPE_STYLE = ['fill', 'stroke', 'stroke-width', 'stroke-dasharray', 'opacity'];
  const LABEL_STYLE = ['color', 'font-family', 'font-size', 'font-weight', 'line-height', 'text-align', 'white-space', 'background-color', 'display', 'margin', 'padding'];
  function inlineDiagrams(root) {
    const diagrams = root.querySelectorAll('svg');
    if (!diagrams.length) return;
    // 样式要挂到页面上才能计算
    const stage = make('div', '', root);
    stage.style.cssText = 'position:absolute;left:-99999px;top:0;width:720px;visibility:hidden;color-scheme:light;';
    document.body.append(stage);
    try {
      for (const svg of diagrams) {
        const values = Array.from(svg.querySelectorAll('*'), (el) => {
          const computed = getComputedStyle(el);
          return [el, (el instanceof SVGElement ? SHAPE_STYLE : LABEL_STYLE).map((name) => `${name}:${computed.getPropertyValue(name)};`).join('')];
        });
        for (const [el, css] of values) if (!/^(style|defs)$/i.test(el.tagName)) el.setAttribute('style', css);
        svg.querySelectorAll('style').forEach((el) => el.remove());
      }
    } finally {
      stage.remove();
      root.remove();
    }
  }

  function inlineStyles(root, theme) {
    inlineDiagrams(root);
    const styles = { ...STYLE, ...COPY_THEMES[theme] };
    // 目录和脚注的页内跳转粘贴后失效，只留文字
    root.querySelectorAll('.mp-note-back').forEach((el) => el.remove());
    root.querySelectorAll('.mp-toc a, .mp-note-ref a').forEach((el) => el.replaceWith(...el.childNodes));
    const special = new Map();
    for (const el of root.querySelectorAll('.mp-callout')) {
      const [color, tint] = CALLOUT_COLORS[/mp-callout-(\w+)/.exec(el.className)[1]];
      special.set(el, `margin:1.2em 0;padding:.8em 1em;border-left:4px solid ${color};border-radius:4px;background:${tint};color:#24262D;`);
      special.set(el.querySelector('.mp-callout-title'), `margin:0 0 .4em;font-weight:700;color:${color};`);
    }
    for (const el of root.querySelectorAll('blockquote > p:last-child')) {
      special.set(el, `${special.get(el) ?? styles.p}margin-bottom:0;`);
    }
    for (const el of root.querySelectorAll('.mp-date')) special.set(el, 'float:right;font-weight:400;font-size:.88em;color:#6B6F7B;');
    // 粘贴的目标大多不支持裁切和旋转，本地图片交给原生代码按参数生成一张
    for (const el of root.querySelectorAll('.mp-photo')) {
      const img = el.querySelector('img');
      const width = Math.round(resume.photoWidth * 96 / 25.4);
      const [tall, radius] = PHOTO_SHAPES[resume.photoShape];
      if (img.src.startsWith('file:')) img.setAttribute('src', `${img.getAttribute('src')}#mp-photo=${photoCrop()}`);
      img.removeAttribute('style');
      special.set(img, `float:${resume.photoSide};width:${width}px;height:${Math.round(width * tall)}px;object-fit:cover;border-radius:${radius};margin:0 ${resume.photoSide === 'left' ? '16px 8px 0' : '0 8px 16px'};`);
      el.replaceWith(img);
    }
    for (const img of root.querySelectorAll('img')) {
      if (special.has(img)) continue;
      const attr = (img.getAttribute('width') || '').trim();
      const turn = turnOf(img);
      const wide = turn ? parseFloat(img.style.getPropertyValue('--turn-w')) || 1 : 1;
      for (const name of ['--turn-w', '--turn-x', '--turn-y', ...(turn ? ['max-width'] : [])]) img.style.removeProperty(name);
      if (turn && img.src.startsWith('file:')) {
        img.style.removeProperty('transform');
        img.setAttribute('src', `${img.getAttribute('src')}#mp-turn=${turn}`);
        for (const name of ['width', 'height']) img.removeAttribute(name);
        if (parseFloat(attr)) img.style.width = attr.endsWith('%') ? `${Math.min(100, parseFloat(attr) * wide).toFixed(1)}%` : `${Math.round(parseFloat(attr) * wide)}px`;
      } else if (parseFloat(attr)) img.style.width = attr.endsWith('%') ? attr : `${parseFloat(attr)}px`;
      const side = /^(left|right)$/i.exec(img.getAttribute('align') || '')?.[1].toLowerCase();
      if (side) img.style.cssText += `float:${side};margin:.3em ${side === 'left' ? '1.2em .6em 0' : '0 .6em 1.2em'};`;
      if (!img.getAttribute('style')) img.removeAttribute('style');
    }
    root.querySelectorAll('p[align], div[align]').forEach((el) => { el.style.textAlign = el.getAttribute('align'); });
    for (const el of root.querySelectorAll('.mp-footnotes')) {
      special.set(el, 'margin-top:2.4em;padding-top:1em;border-top:1px solid #E7E4DC;font-size:.88em;color:#5F6370;');
    }
    root.querySelectorAll('input[type="checkbox"]').forEach((box) => {
      box.replaceWith(document.createTextNode(box.hasAttribute('checked') ? '☑ ' : '☐ '));
    });
    root.querySelectorAll('.task-list').forEach((el) => { el.style.cssText = 'list-style:none;padding-left:.2em;'; });
    root.querySelectorAll('.table-wrap, .code-block').forEach((el) => el.replaceWith(...el.childNodes));
    for (const el of root.querySelectorAll('*')) {
      if (el.closest('svg')) {
        el.removeAttribute('class');
        continue;
      }
      const tag = el.tagName.toLowerCase();
      let css = tag === 'code' && el.parentElement && el.parentElement.tagName === 'PRE' ? PRE_CODE : (special.get(el) ?? styles[tag] ?? '');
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
      if (el.tagName === 'math') {
        out.push(el.querySelector('annotation[encoding="application/x-tex"]')?.textContent ?? el.textContent);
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
  let restoredY = 0;
  let moved = false; // 对齐阅读位置之后又滚动过
  let positionTimer = 0;
  function restoreAnchor() {
    anchorWidth = window.innerWidth;
    scrollToLine(anchor, false);
    restoredY = window.scrollY;
    moved = false;
  }
  // 图片、公式和图表比正文晚完成排版，会把读到的位置推走。还没有滚动过时重新对齐
  function settle() {
    if (!editable && !moved && anchor > 0) restoreAnchor();
  }
  document.addEventListener('load', (event) => {
    if (!(event.target instanceof HTMLImageElement)) return;
    if (event.target.closest('.mp-photo')) fitPhoto(event.target); else fitImage(event.target);
    if (!$content()?.contains(event.target)) return;
    scheduleLayout();
    settle();
  }, true);
  // 源码在阅读位置之前增删了几行，位置跟着平移
  function shiftLine(line, before, after) {
    if (line <= 0 || !before || before === after) return line;
    const a = sourceLines(before);
    const b = sourceLines(after);
    const common = Math.min(a.length, b.length);
    let head = 0;
    while (head < common && a[head] === b[head]) head++;
    if (line < head) return line;
    let tail = 0;
    while (tail < common - head && a[a.length - 1 - tail] === b[b.length - 1 - tail]) tail++;
    const shifted = line >= a.length - tail ? line + b.length - a.length : Math.min(line, Math.max(head, b.length - tail));
    // 前后都有改动时，找回正在读的那一行。同样的文字有多处时取最近的
    let at = Math.min(Math.floor(line), a.length - 1);
    while (at > 0 && !a[at].trim()) at--;
    const offset = Math.round(shifted - line);
    for (let step = 0; step < b.length; step++) {
      for (const i of [at + offset - step, at + offset + step]) {
        if (b[i] === a[at] && a[at].trim()) return line + i - at;
      }
    }
    return shifted;
  }
  window.addEventListener('scroll', () => {
    if (Math.abs(window.scrollY - restoredY) > 2) moved = true;
    clearTimeout(positionTimer);
    positionTimer = setTimeout(() => post({ type: 'position', line: anchorLine() }), 400);
    if (anchorFrame) return;
    anchorFrame = requestAnimationFrame(() => {
      anchorFrame = 0;
      highlightSection();
      // 宽度刚变化时的滚动来自重新排版，不更新锚点
      if (window.innerWidth === anchorWidth) anchor = anchorLine();
    });
  }, { passive: true });
  window.addEventListener('resize', () => {
    if (window.innerWidth === anchorWidth) return;
    layoutResume();
    restoreAnchor();
  });

  // 排好版的正文。编辑时公式、图表和脚注显示为源码，另外渲染一份
  async function previewRoot() {
    if (!editable) {
      await enhancing;
      return $content();
    }
    const root = document.createElement('article');
    root.innerHTML = blank ? '' : previewHTML(parseBlocks(stripFrontMatter(markdown), false));
    fillRaw(root);
    resolveURLs(root);
    decorate(root, null);
    await enhance(root, () => false, () => {}).catch(() => {});
    await settleImages(root);
    return root;
  }

  // ---------- 离屏导出页：PDF、长图和 Word ----------
  // 等公式、图表、字体和图片都就绪。图片最多等 10 秒，下载不到的按缺图处理
  async function ready() {
    await enhancing;
    await document.fonts.ready;
    const pending = Array.from($content().querySelectorAll('img')).filter((img) => !img.complete);
    const loaded = Promise.all(pending.map((img) => new Promise((done) => {
      img.addEventListener('load', done, { once: true });
      img.addEventListener('error', done, { once: true });
    })));
    await Promise.race([loaded, new Promise((done) => setTimeout(done, 10000))]);
    layoutResume();
  }

  // 简历导出：按原始大小排版，返回页数和每张纸的位置
  function sheets() {
    if (!resume) return null;
    exactSheets = true;
    document.body.classList.add('mp-exact');
    layoutResume();
    return { count: sheetCount, width: SHEET.width, height: SHEET.height, step: SHEET.height + SHEET.gap };
  }

  // 打印时 WebKit 会把链接的位置写进 PDF。在标题和脚注前放看不见的链接，导出后据此生成书签和页内跳转
  function markTargets(origin) {
    const root = $content();
    const wanted = new Set(Array.from(root.querySelectorAll('a[href^="#"]'), (a) => anchorTarget(safeDecode(a.getAttribute('href').slice(1)))));
    const targets = [];
    for (const el of root.querySelectorAll('h1, h2, h3, h4, h5, h6, [id]')) {
      const heading = /^H[1-6]$/.test(el.tagName) && el.textContent.trim();
      if (!heading && !wanted.has(el)) continue;
      const flag = make('a', 'mp-target', '\u200b');
      flag.setAttribute('href', origin + targets.length);
      targets.push({ id: el.id, level: heading ? Number(el.tagName[1]) : 0, title: heading ? el.textContent.trim().replace(/\s+/g, ' ') : '' });
      (el.tagName === 'LI' ? el.querySelector('p') || el : el).prepend(flag);
    }
    // 兼容旧写法的锚点统一改成目标自己的 id
    for (const a of root.querySelectorAll('a[href^="#"]')) {
      const target = anchorTarget(safeDecode(a.getAttribute('href').slice(1)));
      if (target?.id) a.setAttribute('href', `#${encodeURIComponent(target.id)}`);
    }
    return targets;
  }

  // 长图太高时分成几张，只在两块内容之间切开
  const pageBreaks = () => ({ height: Math.ceil(document.documentElement.scrollHeight),
    tops: Array.from($content().children, (el) => Math.floor(el.getBoundingClientRect().top + window.scrollY)).filter((y) => y > 0) });

  // Word 的内容模型：段落、列表、表格和代码由原生代码写成 docx，公式、图表和图片记下位置后截图
  let shots = [];
  function wordModel() {
    shots = [];
    const out = [];
    let lists = 0;
    const shot = (el, extra) => {
      const rect = el.getBoundingClientRect();
      return rect.width < 1 || rect.height < 1 ? null : { shot: shots.push(el) - 1, width: rect.width, height: rect.height, ...extra };
    };
    const formula = (el) => {
      const tex = el.querySelector('annotation[encoding="application/x-tex"]')?.textContent || el.textContent;
      const box = el.querySelector('.katex-display > .katex > .katex-html') || el.querySelector('.katex-html');
      if (!box) return { text: tex };
      const size = parseFloat(getComputedStyle(box).fontSize);
      const depth = Math.max(0, ...Array.from(box.querySelectorAll('.strut'), (n) => -parseFloat(n.style.verticalAlign) || 0));
      return shot(box, { alt: tex, depth: depth * size }) || { text: tex };
    };
    const TAG_FORMAT = { STRONG: { b: 1 }, B: { b: 1 }, EM: { i: 1 }, I: { i: 1 }, DEL: { s: 1 }, S: { s: 1 }, STRIKE: { s: 1 },
      U: { u: 1 }, INS: { u: 1 }, MARK: { mark: 1 }, SUP: { sup: 1 }, SUB: { sub: 1 }, CODE: { code: 1 }, KBD: { code: 1 } };
    function runs(nodes, format = {}, into = []) {
      for (const node of nodes) {
        if (node.nodeType === 3) {
          let text = node.data.replace(/\s+/g, ' ');
          if (!into.length || into[into.length - 1].br) text = text.trimStart();
          if (text) into.push({ text, ...format });
          continue;
        }
        if (node.nodeType !== 1 || SKIP_TAGS.has(node.tagName) || node.hidden) continue;
        if (node.classList.contains('mp-math')) into.push({ ...formula(node), ...format });
        else if (node.classList.contains('mp-note-back')) continue;
        else if (node.classList.contains('mp-date')) {
          into.push({ tab: 1 });
          runs(node.childNodes, { ...format, muted: 1 }, into);
        }
        else if (node.tagName === 'BR') into.push({ br: 1 });
        else if (node.tagName === 'INPUT') into.push({ text: node.checked ? '☑ ' : '☐ ' });
        else if (node.classList.contains('mp-photo')) continue;
        else if (node.tagName === 'IMG') {
          const alt = node.getAttribute('alt') || '';
          into.push(node.naturalWidth && shot(node, { alt, src: turnOf(node) ? undefined : node.src }) || { text: alt || '图片' });
        } else if (node.tagName === 'svg' || node.tagName === 'SVG') into.push(shot(node, { alt: '' }) || { text: '' });
        else if (node.tagName === 'A' && node.getAttribute('href')) {
          const href = node.getAttribute('data-mp-href') || node.getAttribute('href');
          runs(node.childNodes, { ...format, ...(href[0] === '#' ? { anchor: anchorTarget(safeDecode(href.slice(1)))?.id } : { href }) }, into);
        } else runs(node.childNodes, { ...format, ...TAG_FORMAT[node.tagName] }, into);
      }
      return into;
    }
    // WebKit 返回 rgb() 形式的颜色
    const colorOf = (el) => (getComputedStyle(el).color.match(/\d+/g) || []).slice(0, 3).map((n) => Number(n).toString(16).padStart(2, '0')).join('');
    function codeLines(pre) {
      const lines = [[]];
      const walk = (node, color) => {
        if (node.nodeType === 3) {
          node.data.split('\n').forEach((part, i) => {
            if (i) lines.push([]);
            if (part) lines[lines.length - 1].push({ text: part, color });
          });
        } else for (const child of node.childNodes) walk(child, node.tagName === 'SPAN' ? colorOf(node) : color);
      };
      walk(pre, '');
      if (lines.length > 1 && !lines[lines.length - 1].length) lines.pop();
      return lines;
    }
    const text = (nodes, place, extra) => {
      const content = runs(nodes);
      while (content.length && (content[content.length - 1].br || !content[content.length - 1].text?.trim() && content[content.length - 1].text !== undefined)) content.pop();
      if (content.length) out.push({ kind: 'text', runs: content, ...place, ...extra });
    };
    function walk(container, place) {
      for (const unit of blockUnits(container)) {
        if (!unit.el) { text(unit.inline, place); continue; }
        const el = unit.el;
        const tag = el.tagName;
        const head = resume && el.hasAttribute('data-mp-head') ? 1 : undefined;
        if (/^H[1-6]$/.test(tag)) text(el.childNodes, place, { heading: Number(tag[1]), id: el.id, head });
        else if (tag === 'P') {
          if (el.classList.contains('mp-math-block') || (el.children.length === 1 && el.querySelector(':scope > .mp-math .katex-display') && el.textContent.trim() === el.firstElementChild.textContent.trim())) text(el.childNodes, place, { align: 'center' });
          else if (blockUnits(el).some((u) => u.el)) walk(el, place);
          else text(el.childNodes, place, el.classList.contains('mp-callout-title') ? { title: 1 } : { head, align: { center: 'center', right: 'right' }[el.style.textAlign || el.getAttribute('align')] });
        } else if (tag === 'HR') out.push({ kind: 'rule' });
        else if (tag === 'UL' || tag === 'OL') {
          const list = { id: ++lists, ordered: tag === 'OL', level: place.list ? place.list.level + 1 : 0, start: Number(el.getAttribute('start') || 1),
            plain: el.classList.contains('task-list') };
          for (const item of el.children) {
            const from = out.length;
            walk(item, { ...place, list: { ...list, continued: true } });
            const first = out[from];
            if (first?.kind === 'text' && first.list?.id === list.id) Object.assign(first, { list: { ...list }, ...(item.id ? { id: item.id } : {}) });
          }
        } else if (tag === 'BLOCKQUOTE') {
          const callout = /mp-callout-(\w+)/.exec(el.className)?.[1];
          walk(el, { ...place, quote: (place.quote || 0) + 1, ...(callout ? { callout } : {}) });
        } else if (tag === 'PRE') out.push({ kind: 'code', lines: codeLines(el), ...place });
        else if (el.classList.contains('code-block')) {
          const diagram = el.querySelector('.mp-diagram svg');
          const image = diagram && shot(diagram, { alt: '图表' });
          if (image) out.push({ kind: 'text', runs: [image], align: 'center', ...place });
          else if (el.querySelector('pre')) out.push({ kind: 'code', lines: codeLines(el.querySelector('pre')), ...place });
        } else if (tag === 'TABLE') {
          const rows = Array.from(el.rows).filter((row) => !row.classList.contains('mp-gap')).map((row) => Array.from(row.cells, (cell) => ({ runs: runs(cell.childNodes), header: cell.tagName === 'TH',
            align: { center: 'center', right: 'right' }[cell.style.textAlign || cell.getAttribute('align')], span: cell.colSpan })));
          const widths = Array.from(el.rows[0]?.cells || [], (cell) => cell.getBoundingClientRect().width);
          if (rows.length) out.push({ kind: 'table', rows, widths });
        } else if (el.classList.contains('mp-front')) continue;
        else {
          if (el.classList.contains('mp-footnotes')) out.push({ kind: 'rule' });
          walk(el, place);
        }
      }
    }
    walk($content(), {});
    return out;
  }
  // 把要截图的内容滚进视口，返回它在视口中的位置
  function shotRect(index) {
    const el = shots[index];
    window.scrollTo(0, window.scrollY + el.getBoundingClientRect().top - 20);
    const { left, top, width, height } = el.getBoundingClientRect();
    return { left, top, width, height };
  }

  function rewriteSource(next) {
    flushEdits();
    if (rejected || next === markdown) return;
    const change = textChange(markdown, next);
    const baseLength = markdown.length;
    undoStack.push({ offset: change.offset, removed: markdown.slice(change.offset, change.offset + change.length), inserted: change.replacement, time: -Infinity });
    redoStack.length = 0;
    render(next, baseHref, editable, renderRevision);
    post({ type: 'edited', revision: renderRevision, sequence: ++editSequence, baseLength, ...change });
    reportState();
  }

  window.MarkPeak = {
    toggleOutline, refreshImages, ready, markTargets, pageBreaks, wordModel, shotRect, sheets,
    // 修改文首信息、修正文字：和可视化编辑走同一条写回通道，可以撤销
    rewrite: rewriteSource, tunePhoto,
    openAt(line) { anchor = line; },
    reveal(line) { scrollToLine(line, false); anchor = line; },
    restyled() { restoreAnchor(); scheduleThumb(); },
    setWriting(options) {
      focusMode = !!options.focus;
      typewriter = !!options.typewriter;
      updateFocus();
    },
    jump: id => anchorTarget(id)?.scrollIntoView(),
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
    setBase,
    discardEdit,
    hasSelection() {
      const sel = window.getSelection();
      return !!(sel && !sel.isCollapsed && $content().contains(sel.anchorNode));
    },
    // 编辑时公式、脚注等显示为源码：没有选中内容就按预览的样子复制全文
    async copyRich(theme) {
      flushEdits();
      const whole = !this.hasSelection() && (!blank || editable) ? await previewRoot() : null;
      return this.richCopy(true, theme, whole);
    },
    richCopy(selectionOnly, theme, whole) {
      const root = whole ? clean(make('div', '', ...whole.cloneNode(true).childNodes)) : fragment(selectionOnly);
      const text = plainText(root);
      // 不支持 MathML 的编辑器会把源码注释也当成正文
      root.querySelectorAll('math annotation').forEach((el) => el.remove());
      inlineStyles(root, theme);
      return { html: `<div style='${BASE}'>${root.innerHTML}</div>`, text };
    },
    async exportPage() {
      flushEdits();
      const root = await previewRoot();
      const title = root.querySelector('h1')?.textContent.trim() || '';
      const images = {};
      for (const img of root.querySelectorAll('img[data-mp-src]')) images[img.getAttribute('src')] = img.getAttribute('data-mp-src');
      const copy = document.createElement('div');
      if (editable || !blank) copy.innerHTML = root.innerHTML;
      // 简历的样式、疏密写在正文容器上，导出后保持同样的版面
      const cv = resume && { style: resume.style, photo: !!resume.photo, left: resume.photoSide === 'left', vars: ($content().style.cssText.match(/--cv-[^;]+/g) || []).join('; ') };
      return { body: clean(copy).innerHTML, title, images, cv };
    },
  };
})();
