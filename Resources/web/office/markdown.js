/* HTML 转 Markdown：标题、嵌套列表、表格、粗斜体、链接、图片、代码、引用和脚注。
   输入来自 mammoth，标签种类有限，不处理任意网页 */
window.toMarkdown = (() => {
  const BLOCKS = new Set(['P', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'UL', 'OL', 'LI', 'TABLE', 'PRE', 'BLOCKQUOTE', 'HR', 'DIV', 'DL', 'DT', 'DD']);
  const isBlock = (node) => node.nodeType === 1 && BLOCKS.has(node.tagName);
  const WORD = /[\p{L}\p{N}]/u, SPACE = /\s/, PUNCTUATION = /[\p{P}\p{S}]/u;

  /** 会被当成语法的字符加反斜杠 */
  const escape = (text) => text.replace(/[\\`*[\]<$~]/g, '\\$&').replace(/_/g, (_, at, all) => (WORD.test(all[at - 1] ?? ' ') && WORD.test(all[at + 1] ?? ' ') ? '_' : '\\_')).replace(/&(?=#?\w+;)/g, '\\&');
  /** 行首会变成标题、列表、引用或分隔线的写法 */
  const guard = (line) => line.replace(/^(\s*)(#{1,6}(?=\s|$)|[-+](?=\s|$)|>|={2,}\s*$|-{2,}\s*$)/, '$1\\$2').replace(/^(\s*\d{1,9})([.)])(?=\s|$)/, '$1\\$2');
  const address = (url) => (/[\s()<>]/.test(url) ? url.replace(/[\s()<>]/g, (c) => encodeURIComponent(c).replace('(', '%28').replace(')', '%29')) : url);

  /** 图片是旁边的文件，名字里的 # ? % 等在地址里有特殊含义，要转义。网址里的这些字符不能动 */
  const local = (path) => path.replace(/[\s()<>#?%[\]\\&]/g, (c) => (c === '(' ? '%28' : c === ')' ? '%29' : encodeURIComponent(c)));

  function inline(node, state) {
    let output = '';
    const children = Array.from(node.childNodes);
    children.forEach((child, index) => {
      if (child.nodeType === 3) { output += escape(child.data.replace(/[ \t\r\n]+/g, ' ')); return; }
      if (child.nodeType !== 1) return;
      const tag = child.tagName;
      if (tag === 'BR') output += state.cell || state.heading ? (state.heading ? ' ' : '<br>') : '  \n';
      else if (tag === 'IMG') { const src = state.image(child.getAttribute('src') ?? ''); if (src) output += `![${escape((child.getAttribute('alt') ?? '').replace(/\s+/g, ' ').trim())}](${local(src)})`; }
      else if (tag === 'INPUT') output += child.checked || child.hasAttribute('checked') ? '[x] ' : '[ ] ';
      else if (tag === 'CODE') output += code(child.textContent);
      else if (tag === 'A') output += link(child, state);
      else if (tag === 'STRONG' || tag === 'B') output += state.heading ? inline(child, state) : wrap('**', 'strong', child, children[index + 1], output, { ...state });
      else if (tag === 'EM' || tag === 'I') output += wrap('*', 'em', child, children[index + 1], output, state);
      else if (tag === 'S' || tag === 'DEL' || tag === 'STRIKE') output += wrap('~~', 'del', child, children[index + 1], output, state);
      else if ((tag === 'SUP' || tag === 'SUB') && !child.querySelector('a[href^="#"]')) { const inner = inline(child, state); if (inner.trim()) output += `<${tag.toLowerCase()}>${inner}</${tag.toLowerCase()}>`; }
      else output += inline(child, state);
    });
    return output;
  }

  /** 首尾空格移到标记外面。两侧紧挨文字、内侧又是标点时，标准语法不认这种写法，改用 HTML 标签 */
  function wrap(mark, tag, node, next, before, state) {
    const inner = inline(node, state), text = inner.trim();
    if (!text) return inner;
    const lead = /^\s*/.exec(inner)[0], trail = /\s*$/.exec(inner)[0];
    const previous = lead ? ' ' : before.slice(-1), following = trail ? ' ' : (next?.textContent ?? '').slice(0, 1);
    const tight = (outside, inside) => outside && !SPACE.test(outside) && !PUNCTUATION.test(outside) && PUNCTUATION.test(inside);
    const shown = node.textContent.trim();
    const plain = tight(previous, shown[0]) || tight(following, shown.at(-1)) || previous === mark[0] || text.includes('\n\n');
    return lead + (plain ? `<${tag}>${text}</${tag}>` : mark + text + mark) + trail;
  }

  function code(text) {
    if (!text) return '';
    const longest = Math.max(0, ...Array.from(text.matchAll(/`+/g), (m) => m[0].length)), fence = '`'.repeat(longest + 1);
    const body = text.replace(/\s*\n\s*/g, ' '), pad = /^`|`$|^ .* $/.test(body) ? ' ' : '';
    return fence + pad + body + pad + fence;
  }

  function link(node, state) {
    const href = node.getAttribute('href') ?? '', note = /^#(?:foot|end)note-(?!ref-)(.+)$/.exec(href);
    if (note) return `[^${note[1]}]`;
    const text = inline(node, state).trim();
    if (!/^(https?|mailto|ftp):/i.test(href)) return inline(node, state);
    if (!text) return '';
    return node.textContent.trim() === href && !/[\s<>]/.test(href) ? `<${href}>` : `[${text}](${address(href)})`;
  }

  /** 一组相邻的行内内容作为一段，块级内容各自成段 */
  function blocks(node, state) {
    const output = [];
    let run = document.createElement('p');
    const flush = () => { if (run.childNodes.length) { const text = paragraph(run, state); if (text) output.push(text); } run = document.createElement('p'); };
    for (const child of Array.from(node.childNodes)) {
      if (!isBlock(child)) { run.append(child.cloneNode(true)); continue; }
      flush();
      const text = block(child, state);
      if (text) output.push(text);
    }
    flush();
    return output;
  }
  const paragraph = (node, state) => inline(node, state).split('\n').map((line, index, all) => guard(index < all.length - 1 ? line.replace(/^ +/, '') : line.trim())).join('\n').replace(/^\s*\n|\s+$/g, '').trim();

  function block(node, state) {
    const tag = node.tagName;
    if (/^H[1-6]$/.test(tag)) { const text = inline(node, { ...state, heading: true }).replace(/\s+/g, ' ').trim().replace(/(\s)(#+)$/, '$1\\$2'); return text && `${'#'.repeat(+tag[1])} ${text}`; }
    if (tag === 'HR') return '---';
    if (tag === 'PRE') { const text = node.textContent.replace(/\n+$/, ''), fence = '`'.repeat(Math.max(3, ...Array.from(text.matchAll(/^`{3,}/gm), (m) => m[0].length + 1))); return `${fence}\n${text}\n${fence}`; }
    if (tag === 'UL' || tag === 'OL') return list(node, state);
    if (tag === 'TABLE') return table(node, state);
    if (tag === 'BLOCKQUOTE') return blocks(node, state).join('\n\n').split('\n').map((line) => (line ? `> ${line}` : '>')).join('\n');
    if (tag === 'P' && !Array.from(node.children).some(isBlock)) return paragraph(node, state);
    return blocks(node, state).join('\n\n');
  }

  function list(node, state) {
    const ordered = node.tagName === 'OL';
    let number = parseInt(node.getAttribute('start') ?? '1', 10) || 1;
    const items = Array.from(node.children).filter((child) => child.tagName === 'LI').map((item) => {
      const marker = ordered ? `${number++}. ` : '- ', parts = blocks(item, state), indent = ' '.repeat(marker.length);
      // 列表项里只有文字和下级列表时不空行，保持紧凑
      const text = parts.reduce((all, part, index) => (index === 0 ? part : all + (/^(?:- |\d+\. )/.test(part) ? '\n' : '\n\n') + part), '');
      return marker + text.split('\n').map((line, index) => (index && line ? indent + line : line)).join('\n');
    });
    return items.join('\n');
  }

  function table(node, state) {
    const rows = [], spans = [];
    for (const line of Array.from(node.querySelectorAll('tr')).filter((row) => row.closest('table') === node)) {
      const cells = [];
      const skip = () => { while (spans[cells.length] > 0) { spans[cells.length]--; cells.push(''); } };
      for (const cell of line.children) {
        skip();
        const text = blocks(cell, { ...state, cell: true }).join('<br>').replace(/\s*\n\s*/g, '<br>').replace(/\|/g, '\\|');
        const wide = Math.min(100, cell.colSpan || 1), tall = Math.min(1000, cell.rowSpan || 1);
        // Markdown 没有合并单元格，合并掉的位置留空
        for (let i = 0; i < wide; i++) { if (tall > 1) spans[cells.length] = tall - 1; cells.push(i ? '' : text); }
      }
      skip();
      rows.push(cells);
    }
    const width = Math.max(0, ...rows.map((row) => row.length));
    if (!width) return '';
    // 整张表只有一格通常是文本框或提示框，按正文处理
    if (rows.length === 1 && width === 1) return blocks(node.querySelector('td, th'), state).join('\n\n');
    const line = (row) => `| ${Array.from({ length: width }, (_, i) => row[i] ?? '').join(' | ')} |`;
    return [line(rows[0]), `|${' --- |'.repeat(width)}`, ...rows.slice(1).map(line)].join('\n');
  }

  /** image(src) 返回图片在 Markdown 里的地址 */
  return (html, image) => {
    const { body } = new DOMParser().parseFromString(html, 'text/html'), state = { image }, notes = [];
    for (const item of Array.from(body.querySelectorAll('li[id^="footnote-"], li[id^="endnote-"]'))) {
      const id = /note-(.+)$/.exec(item.id)?.[1];
      if (!id) continue;
      item.querySelectorAll('a[href^="#footnote-ref"], a[href^="#endnote-ref"]').forEach((back) => back.remove());
      notes.push(`[^${id}]: ${blocks(item, state).join('\n\n').replace(/\n(?=.)/g, '\n    ')}`);
      const parent = item.parentElement;
      item.remove();
      if (!parent.children.length) parent.remove();
    }
    // 相邻的同类标记合并，否则会出现 **甲****乙**
    for (const node of Array.from(body.querySelectorAll('strong, em, s, code'))) if (node.previousSibling?.nodeName === node.nodeName) { node.previousSibling.append(...node.childNodes); node.remove(); }
    return [...blocks(body, state), ...notes].join('\n\n').replace(/[ \t]+$/gm, (spaces, at, all) => (spaces === '  ' && all[at + 2] === '\n' && all[at + 3] !== '\n' ? spaces : '')) + '\n';
  };
})();
