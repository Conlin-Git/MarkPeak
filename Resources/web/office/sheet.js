/* 表格页：把文件内容交给适配层显示，处理查找、筛选、复制、编辑和导出 */
window.Sheet = (() => {
  const post = (type, info = {}) => window.webkit?.messageHandlers?.office?.postMessage({ type, ...info });
  const NUMBER = /^[-+]?[¥$€£]?\s?(\d{1,3}(,\d{3})+|\d+)?(\.\d+)?%?$/;
  const SPARE = { rows: 30, cols: 3 }; // 可编辑时留出的空行空列
  const NUMERIC = { align: 'right', number: true };
  const key = (r, c) => `${r},${c}`;
  let grid, sheets = [], book = null, current = 0, readonly = true, undoStack = [], redoStack = [], panel = null, restoring = false;
  let search = { query: '', hits: [], index: -1 };

  // ---- 数据源 ----

  // 行内用 \x1f 分隔各格，行之间用 \x1e。内容里碰巧有这些字符时，两端都写成 \x1d 加 0、1、2，免得错位
  const pack = (cells) => cells.map((text) => text.replace(/[\x1d-\x1f]/g, (char) => `\x1d${char.charCodeAt(0) - 0x1d}`)).join('\x1f');
  const unpack = (line) => { const cells = line.split('\x1f'); return line.includes('\x1d') ? cells.map((text) => text.replace(/\x1d([0-2])/g, (_, n) => String.fromCharCode(0x1d + +n))) : cells; };

  /** 文本表格：每行是一段用 \x1f 分隔的文字，显示到时才拆开 */
  class TextSource {
    constructor({ rows, columns }) {
      this.lines = rows; this.cache = new Map(); this.widths = []; this.usedCols = columns; this.merges = []; this.freeze = [rows.length > 1 ? 1 : 0, 0];
    }
    get usedRows() { return this.lines.length; }
    get rowCount() { return Math.max(1, this.usedRows + (readonly ? 0 : SPARE.rows)); }
    get colCount() { return Math.max(1, this.usedCols + (readonly ? 0 : SPARE.cols)); }
    cells(r) {
      let cells = this.cache.get(r);
      if (!cells) {
        if (this.cache.size > 5000) this.cache.clear();
        this.cache.set(r, cells = unpack(this.lines[r] ?? ''));
      }
      return cells;
    }
    text(r, c) { return this.cells(r)[c] ?? ''; }
    input(r, c) { return this.text(r, c); }
    style(r, c) { return NUMBER.test(this.text(r, c)) && this.text(r, c) !== '' ? NUMERIC : undefined; }
    rowHeight() { return undefined; }
    colWidth(c) {
      return this.widths[c] ??= (() => {
        // 量前面一百行，再在全表里均匀取一百行：编号、金额往往越往后越长
        const count = this.lines.length, step = Math.max(1, Math.floor(count / 100)), sample = new Set([count - 1]);
        for (let r = 0; r < Math.min(count, 100); r++) sample.add(r);
        for (let r = 0; r < count; r += step) sample.add(r);
        let wide = 48;
        for (const r of sample) wide = Math.max(wide, measure(this.text(r, c).split('\n')[0].slice(0, 60)) + 24);
        return c >= this.usedCols ? 90 : Math.min(320, Math.ceil(wide));
      })();
    }
    set(r, c, text) {
      while (this.lines.length <= r) this.lines.push('');
      const cells = this.cells(r);
      while (cells.length <= c) cells.push('');
      cells[c] = text;
      this.lines[r] = pack(cells);
      this.usedCols = Math.max(this.usedCols, cells.length);
    }
  }

  const ruler = document.createElement('canvas').getContext('2d');
  ruler.font = '13px -apple-system, "PingFang SC", sans-serif';
  const measure = (text) => ruler.measureText(text).width;

  /** 工作表的范围和一格的字数。旧版 .xls 小得多，超出的写进去会绕回开头，损坏文件 */
  const limits = (book) => (book.format === 'xls' ? { rows: 65536, cols: 256, length: 32767 } : { rows: 1048576, cols: 16384, length: Infinity });

  class BookSource {
    constructor(sheet, book) {
      Object.assign(this, { sheet, book, merges: sheet.merges, freeze: sheet.freeze, looks: new Map() });
      this.usedRows = 0; this.usedCols = 0;
      const { data } = sheet;
      data.forEach((row, r) => row?.forEach((cell, c) => { const look = book.styles[cell?.xf]; if (cell && (cell.t !== 'z' || look?.fill || Object.keys(look?.border ?? {}).length)) { this.usedRows = Math.max(this.usedRows, r + 1); this.usedCols = Math.max(this.usedCols, c + 1); } }));
      for (const { e } of sheet.merges) { this.usedRows = Math.max(this.usedRows, e.r + 1); this.usedCols = Math.max(this.usedCols, e.c + 1); }
    }
    get rowCount() { return Math.min(limits(this.book).rows, Math.max(1, this.usedRows + (readonly ? 0 : SPARE.rows))); }
    get colCount() { return Math.min(limits(this.book).cols, Math.max(1, this.usedCols + (readonly ? 0 : SPARE.cols))); }
    cell(r, c) { return this.sheet.data[r]?.[c]; }
    text(r, c) { return Workbook.display(this.cell(r, c)); }
    input(r, c) { return Workbook.editable(this.cell(r, c), this.book.date1904); }
    style(r, c) {
      const cell = this.cell(r, c);
      if (!cell) return undefined;
      const id = `${cell.xf}${cell.t}`;
      let look = this.looks.get(id);
      if (!look) {
        const base = this.book.styles[cell.xf ?? 0] ?? {};
        look = { ...base, valign: base.valign ?? 'bottom', number: cell.t === 'n', align: base.align && base.align !== 'general' ? base.align : cell.t === 'n' ? 'right' : cell.t === 'b' || cell.t === 'e' ? 'center' : 'left' };
        this.looks.set(id, look);
      }
      return look;
    }
    rowHeight(r) { const row = this.sheet.rows[r]; return row?.hidden ? 0 : row?.height ? Math.max(12, row.height) : undefined; }
    colWidth(c) { const col = this.sheet.cols[c]; return col?.hidden ? 0 : col?.width ? Math.min(800, Math.max(8, col.width)) : 88; }
    set(r, c, cell) {
      (this.sheet.data[r] ??= [])[c] = cell;
      if (cell && cell.t !== 'z') { this.usedRows = Math.max(this.usedRows, r + 1); this.usedCols = Math.max(this.usedCols, c + 1); }
    }
  }

  const source = () => sheets[current]?.source;

  // ---- 载入与状态 ----

  /** options：{ kind: 'text' | 'book', url, editable, columns, state } */
  async function load(options) {
    grid ??= new SpreadsheetAdapter(document.getElementById('grid'), {
      select: selectionChanged, scroll: remember, edit, filter: openFilter, blocked: () => post('blocked'),
      menu: (x, y) => post('menu', { x, y }), editing: (on) => post('editing', { on }), typing: (on) => post('typing', { on }),
    });
    paintTheme();
    const response = await fetch(options.url);
    if (!response.ok) throw new Error('unreadable');
    undoStack = []; redoStack = []; search = { query: '', hits: [], index: -1 };
    if (options.kind === 'text') {
      const text = await response.text();
      book = null; readonly = !options.editable;
      sheets = [{ name: '', source: new TextSource({ rows: options.rows ? text.split('\x1e') : [], columns: options.columns }) }];
    } else {
      book = await Workbook.open(new Uint8Array(await response.arrayBuffer()));
      readonly = !options.editable || !book.base || !!book.reasons.length;
      sheets = book.sheets.map((sheet) => ({ name: sheet.name, sheet, source: new BookSource(sheet, book) }));
    }
    if (!sheets.length) throw new Error('empty');
    const { state } = options;
    restoring = true;
    show(Math.min(state?.sheet ?? 0, sheets.length - 1), state);
    restoring = false;
    report();
    grid.focus();
    return { sheets: sheets.map(({ name }) => name), reasons: book?.reasons ?? [], note: book?.note ?? '', readonly };
  }

  function show(index, state) {
    if (!restoring && grid.editing) grid.commit();
    closeFilter();
    if (sheets[current] && grid.data && !restoring) {
      sheets[current].view = capture();
      sheets[current].visibleRows = matchingRows();
    }
    current = index;
    const sheet = sheets[index], saved = state ?? sheet.view;
    grid.load(sheet.source, { readonly, freeze: saved?.freeze });
    if (saved?.filter) {
      grid.filtering = { row: saved.filter.row, columns: new Map(saved.filter.columns.map(([c, values]) => [c, new Set(values)])) };
      applyFilter(saved.filter.held);
    }
    if (saved) {
      const { rows, cols } = grid, [r, c, r2, c2] = saved.selection;
      grid.select(Math.min(r, rows.count - 1), Math.min(c, cols.count - 1), Math.min(r2, rows.count - 1), Math.min(c2, cols.count - 1), false, saved.pastedEnds && new Map(saved.pastedEnds));
      grid.scrollTo(saved.x, saved.y);
    }
    grid.marks = marks();
    grid.paint();
    remember();
  }

  const capture = () => {
    const { r, c, top, left, bottom, right } = grid.selection;
    return { sheet: current, ...grid.scroll, selection: [r, c, r === bottom ? top : bottom, c === right ? left : right],
      pastedEnds: grid.pastedEnds ? [...grid.pastedEnds] : undefined, freeze: [...grid.data.freeze],
      filter: grid.filtering && { row: grid.filtering.row, held: grid.filtering.held, columns: [...grid.filtering.columns].map(([col, values]) => [col, [...values]]) } };
  };
  function remember() { if (!restoring && grid?.data) post('state', { state: JSON.stringify(capture()), frozen: grid.data.freeze.some(Boolean), filtering: !!grid.filtering, sheet: current }); }

  function report() {
    if (restoring || !grid?.data) return;
    const { r, c, top, left, bottom, right } = grid.selection, data = source(), row = grid.rowOf(r);
    const cell = data.cell?.(row, c);
    const name = (y, x) => XLSX.utils.encode_cell({ r: grid.rowOf(y), c: x });
    post('select', { range: top === bottom && left === right || grid.mergeAt(r, c) && !(bottom > r + 200) && top === r && left === c && grid.mergeAt(r, c).e.r === bottom && grid.mergeAt(r, c).e.c === right ? name(r, c) : `${name(top, left)}:${name(bottom, right)}`, content: (cell?.f ? '=' + cell.f : data.input(row, c)).slice(0, 500), area: [grid.rowOf(top), left, grid.rowOf(bottom), right], rows: data.usedRows, columns: data.usedCols, shown: grid.view ? grid.view.length - filterHead() - (grid.filtering.held?.length ?? 0) : -1 });
    remember();
  }

  // ---- 外观 ----

  let palette = null;
  function theme(colors) { palette = colors; paintTheme(); }
  function paintTheme() {
    if (!palette) return;
    for (const [name, value] of Object.entries(palette)) if (name !== 'dark') document.documentElement.style.setProperty(`--${name}`, value);
    const mix = (color, alpha) => color + Math.round(alpha * 255).toString(16).padStart(2, '0');
    grid?.theme({ ...palette, edge: mix(palette.dim, 0.45), headOn: mix(palette.accent, 0.14), mark: palette.dark ? '#ffd60a55' : '#ffd60a80' });
  }

  // ---- 冻结 ----

  function freeze(on) {
    const own = source().freeze;
    grid.setFreeze(on ? (own.some(Boolean) ? own : [1, 0]) : [0, 0]);
    remember();
  }

  // ---- 筛选 ----

  const filterHead = () => (grid.filtering ? grid.filtering.row + 1 : 0);

  function filter(on) {
    if (grid.editing) grid.commit();
    closeFilter();
    grid.filtering = on ? { row: Math.max(0, grid.data.freeze[0] - 1), columns: new Map() } : null;
    if (grid.view) grid.setRows(null); else grid.paint();
    refreshFind();
    report();
  }

  // 改动筛选列时选区仍指向原记录。Tab、粘贴后的删除和鼠标落点都依赖这一点。
  // 临时留在屏幕上的行不参与查找和导出，选区离开后再从视图中移除。
  function matchingRows() {
    const held = grid.filtering?.held;
    if (!held?.length) return grid.view;
    const skip = new Set(held);
    return grid.view.filter(r => !skip.has(r));
  }

  function selectionChanged() {
    const held = grid.filtering?.held;
    if (!restoring && held?.length) {
      const { top, bottom } = grid.selection;
      const first = grid.rowOf(top), last = grid.rowOf(bottom);
      const released = new Set(held.filter(row => row < first || row > last));
      if (released.size) {
        grid.filtering.held = held.filter(row => !released.has(row));
        grid.setRows(grid.view.filter(row => !released.has(row)));
        return;
      }
    }
    report();
  }

  function applyFilter(keep) {
    const { row, columns } = grid.filtering, data = source();
    grid.filtering.held = null;
    if (!columns.size) { if (grid.view) grid.setRows(null); return; }
    const view = Array.from({ length: row + 1 }, (_, i) => i), filters = [...columns], held = [];
    const retain = new Set(keep);
    for (let r = row + 1; r < data.usedRows; r++) {
      if (data.rowHeight(r) === 0) continue;
      if (filters.every(([c, values]) => values.has(data.text(r, c)))) view.push(r);
      else if (retain.has(r)) { view.push(r); held.push(r); }
    }
    grid.setRows(view);
    grid.filtering.held = held;
  }

  function closeFilter() { panel?.remove(); panel = null; }

  /** 列出这一列的不同内容，勾选要显示的 */
  function openFilter(c, { left, top }) {
    closeFilter();
    const data = source(), { row, columns } = grid.filtering, counts = new Map();
    // 其他列的筛选先生效，与 Excel 一致
    const others = [...columns].filter(([col]) => col !== c);
    for (let r = row + 1; r < data.usedRows; r++) if (data.rowHeight(r) !== 0 && others.every(([col, values]) => values.has(data.text(r, col)))) { const text = data.text(r, c); counts.set(text, (counts.get(text) ?? 0) + 1); }
    const values = [...counts.keys()].sort((a, b) => a.localeCompare(b, 'zh-CN', { numeric: true }));
    const chosen = new Set(columns.get(c) ?? values);
    panel = document.createElement('div');
    panel.className = 'filter-panel';
    panel.innerHTML = '<input type="search" placeholder="搜索这一列"><ul></ul><footer><button class="reset">清除筛选</button><button class="main">应用</button></footer>';
    const [box, list] = [panel.querySelector('input'), panel.querySelector('ul')];
    const matching = () => { const query = box.value.trim().toLowerCase(); return query ? values.filter((value) => value.toLowerCase().includes(query)) : values; };
    const draw = () => {
      const found = matching(), item = (text, on, count, change) => {
        const line = document.createElement('li'), label = document.createElement('label'), check = document.createElement('input'), name = document.createElement('span'), total = document.createElement('small');
        check.type = 'checkbox'; check.checked = on; check.onchange = () => { change(check.checked); draw(); };
        name.textContent = text; total.textContent = count; label.append(check, name, total); line.append(label);
        return line;
      };
      const rows = [item(box.value.trim() ? '全选搜索结果' : '全选', found.length > 0 && found.every((value) => chosen.has(value)), '', (on) => found.forEach((value) => (on ? chosen.add(value) : chosen.delete(value))))];
      for (const value of found.slice(0, 300)) rows.push(item(value === '' ? '（空白）' : value, chosen.has(value), counts.get(value), (on) => (on ? chosen.add(value) : chosen.delete(value))));
      if (found.length > 300) { const more = document.createElement('li'); more.innerHTML = `<small>还有 ${found.length - 300} 项，输入文字缩小范围</small>`; rows.push(more); }
      list.replaceChildren(...rows);
    };
    const apply = () => {
      // 搜索时只保留搜到的
      const kept = matching().filter((value) => chosen.has(value));
      if (kept.length === values.length) columns.delete(c); else columns.set(c, new Set(kept));
      closeFilter(); applyFilter(); refreshFind(); grid.paint(); grid.focus(); report();
    };
    box.oninput = () => { if (box.value.trim() && !columns.has(c)) matching().forEach((value) => chosen.add(value)); draw(); };
    panel.onkeydown = (event) => { event.stopPropagation(); if (event.key === 'Escape') { closeFilter(); grid.focus(); } else if (event.key === 'Enter' && !event.isComposing) apply(); };
    panel.querySelector('.main').onclick = apply;
    panel.querySelector('.reset').onclick = () => { columns.delete(c); closeFilter(); applyFilter(); refreshFind(); grid.paint(); grid.focus(); report(); };
    draw();
    document.body.append(panel);
    panel.style.left = `${Math.max(6, Math.min(left, innerWidth - 240))}px`;
    panel.style.top = `${Math.max(6, Math.min(top + 14, innerHeight - panel.offsetHeight - 8))}px`;
    box.focus();
  }
  addEventListener('mousedown', (event) => { if (panel && !panel.contains(event.target)) closeFilter(); }, true);

  // ---- 查找 ----

  const LIMIT = 5000;
  function marks() { return search.query ? new Set(search.hits.filter((hit) => hit.sheet === current).map((hit) => key(hit.r, hit.c))) : null; }

  function atOrAfter(hits, r, c) {
    const index = hits.findIndex(hit => hit.sheet > current || hit.sheet === current && (hit.r > r || hit.r === r && hit.c >= c));
    return index < 0 ? hits.length : index;
  }

  /** 在所有工作表里找，从当前位置往后跳到第一处 */
  function find(query, keep = false) {
    if (!keep && grid.editing) grid.commit();
    const wanted = query.toLowerCase(), hits = [];
    if (wanted) for (let step = 0; step < sheets.length && hits.length < LIMIT; step++) {
      const { source: data } = sheets[step];
      const rows = step === current ? matchingRows() : sheets[step].visibleRows, count = rows ? rows.length : data.usedRows;
      for (let i = 0; i < count && hits.length < LIMIT; i++) {
        const r = rows ? rows[i] : i;
        if (data.lines && !data.lines[r]?.toLowerCase().includes(wanted) && !data.lines[r]?.includes('\x1d')) continue;
        const width = data.lines ? data.usedCols : (data.sheet.data[r]?.length ?? 0);
        for (let c = 0; c < width && hits.length < LIMIT; c++) if (data.text(r, c).toLowerCase().includes(wanted)) hits.push({ sheet: step, r, c });
      }
    }
    return displayFind(query, hits, keep);
  }
  function displayFind(query, hits, keep) {
    const { r, c } = grid.selection, at = grid.rowOf(r);
    let index = atOrAfter(hits, at, c);
    if (keep) {
      const hit = hits[index];
      if (!hit || hit.sheet !== current || hit.r !== at || hit.c !== c) index = -1;
    } else if (index === hits.length) index = hits.length ? 0 : -1;
    search = { query, hits, index };
    grid.marks = marks();
    if (index >= 0 && !keep) reveal(); else grid.paint();
    return status();
  }
  // 数据或可见行发生变化时更新计数和标记，不移动用户正在编辑的选区。
  function refreshFind(cell) {
    const { query, hits } = search;
    if (!query) return;
    // 单格修改只调整这一格。结果已截断时可能要补入后面的命中，此时重新查找。
    if (!cell || hits.length >= LIMIT) { post('findChanged', { query, ...find(query, true) }); return; }
    const [r, c] = cell, index = atOrAfter(hits, r, c), hit = hits[index];
    const existing = hit?.sheet === current && hit.r === r && hit.c === c;
    const matches = (!grid.view || grid.view.includes(r) && !grid.filtering.held?.includes(r)) && source().text(r, c).toLowerCase().includes(query.toLowerCase());
    if (existing && !matches) hits.splice(index, 1);
    if (!existing && matches) hits.splice(index, 0, { sheet: current, r, c });
    post('findChanged', { query, ...displayFind(query, hits, true) });
  }
  function step(by) {
    if (grid.editing) grid.commit();
    const { hits } = search;
    if (hits.length) {
      // 编辑后选区可能不再命中。第一次前进或后退从选区出发，不能跳过最近的一项。
      const { r, c } = grid.selection;
      const next = search.index < 0 ? atOrAfter(hits, grid.rowOf(r), c) + (by < 0 ? -1 : 0) : search.index + by;
      search.index = (next + hits.length) % hits.length;
      reveal();
    }
    return status();
  }
  function reveal() {
    const hit = search.hits[search.index];
    if (hit.sheet !== current) show(hit.sheet);
    const r = grid.view ? grid.view.indexOf(hit.r) : hit.r;
    if (r >= 0) grid.select(r, hit.c);
  }
  const status = () => ({ index: search.index + 1, count: search.hits.length, limited: search.hits.length >= LIMIT });

  // ---- 编辑 ----

  function edit(edits) {
    if (readonly || !edits.length) return false;
    const sheet = sheets[current], data = sheet.source, size = [data.rowCount, data.colCount];
    if (book) {
      if (edits.some(([r, c]) => sheet.sheet.locked.some(({ s, e }) => s.r <= r && r <= e.r && s.c <= c && c <= e.c))) { post('flash', { text: '「表格」的标题行要在 Excel 里修改' }); return false; }
      const most = limits(book);
      if (edits.some(([r, c]) => r >= most.rows || c >= most.cols)) { post('flash', { text: '超出了工作表的范围' }); return false; }
      if (edits.some(([, , text]) => text.length > most.length)) { post('flash', { text: `旧版 .xls 的一格最多 ${most.length} 个字，没有写入` }); return false; }
      const changes = edits.map(([r, c, text]) => {
        const before = data.cell(r, c);
        return { r, c, before, after: Workbook.parse(text, before?.xf === undefined ? likeAbove(data, r, c) ?? before : before, book.date1904) };
      });
      undoStack.push({ sheet: current, changes }); redoStack = [];
      put(current, changes, 'after');
    } else {
      for (const [r, c, text] of edits) data.set(r, c, text);
      post('edit', { edits });
    }
    const refilter = grid.filtering?.columns.size && edits.some(([, c]) => grid.filtering.columns.has(c));
    if (size[0] !== data.rowCount || size[1] !== data.colCount) grid.build();
    if (refilter) {
      // 用户只能编辑可见行。只检查改过的行，不在一次键盘或鼠标操作中重建整张表。
      const { row, columns } = grid.filtering, held = new Set(grid.filtering.held), filters = [...columns];
      for (const r of new Set(edits.map(([r]) => r))) {
        if (r <= row || filters.every(([c, values]) => values.has(data.text(r, c)))) held.delete(r);
        else held.add(r);
      }
      grid.filtering.held = [...held];
    }
    grid.refresh(); refreshFind(!refilter && edits.length === 1 ? edits[0] : null); report();
    return true;
  }

  /** 在表格下方续写时，沿用上面两行共同的格式，日期和金额才不会变成普通文字 */
  function likeAbove(data, r, c) {
    const above = data.cell(r - 1, c), next = data.cell(r - 2, c);
    return above?.xf !== undefined && above.xf === next?.xf ? { xf: above.xf, z: above.z } : undefined;
  }

  function put(index, changes, side) {
    const { sheet, source: data } = sheets[index];
    for (const change of changes) {
      const { r, c } = change, cell = change[side], id = `${index},${r},${c}`;
      if (!book.original.has(id)) book.original.set(id, data.cell(r, c));
      data.set(r, c, cell);
      const row = sheet.edits.get(r) ?? new Map();
      if (book.original.get(id) === cell) { row.delete(c); book.original.delete(id); } else row.set(c, cell ?? { t: 'z', gone: true });
      if (row.size) sheet.edits.set(r, row); else sheet.edits.delete(r);
    }
    dirty();
  }
  const dirty = () => post('dirty', { dirty: book.sheets.some((sheet) => sheet.edits.size), undo: undoStack.length > 0, redo: redoStack.length > 0 });

  function travel(side) {
    if (grid.editing) grid.commit();
    // 提交输入会清空重做记录，之后再取得当前的操作栈。
    const [from, to] = side === 'before' ? [undoStack, redoStack] : [redoStack, undoStack];
    const step = from.pop();
    if (!step) return;
    to.push(step);
    if (step.sheet !== current) show(step.sheet);
    put(step.sheet, step.changes, side);
    // 撤销可能让之前隐藏的整行重新出现，选区和跨表查找都要使用新的可见行。
    const refilter = grid.filtering?.columns.size && step.changes.some(({ c }) => grid.filtering.columns.has(c));
    const { r, c } = step.changes[0];
    if (refilter) {
      // 首个目标若原本就不可见，只保留选区锚点，不能把本次撤销涉及的其他行都暂留。
      applyFilter([grid.view.includes(r) ? r : grid.rowOf(grid.selection.r)]);
    } else grid.build();
    const row = grid.view ? grid.view.indexOf(r) : r;
    if (row >= 0) grid.select(row, c);
    grid.refresh(); refreshFind(!refilter && step.changes.length === 1 ? [r, c] : null); report();
  }
  const undo = () => travel('before'), redo = () => travel('after');

  /** 字节逐个映射成字符传给原生端，比 Base64 小三分之一 */
  const latin = (bytes) => { const parts = []; for (let i = 0; i < bytes.length; i += 32768) parts.push(String.fromCharCode.apply(null, bytes.subarray(i, i + 32768))); return parts.join(''); };
  let saving = null;
  async function save() {
    grid.commit();
    // 生成要一会儿，期间还可能继续编辑，所以按这一刻的修改写，写了什么才对得上
    const taken = book.sheets.map((sheet) => new Map([...sheet.edits].map(([r, row]) => [r, new Map(row)])));
    const bytes = await Workbook.save({ ...book, sheets: book.sheets.map((sheet, index) => ({ ...sheet, edits: taken[index] })) });
    saving = { taken, bytes };
    return latin(bytes);
  }
  /** 写盘成功后，以新文件为准；保存期间又改过或撤销过的格子和文件不一样，仍算未保存 */
  function saved() {
    book.base = saving.bytes;
    sheets.forEach(({ sheet, source: data }, index) => {
      for (const [r, row] of saving.taken[index]) for (const [c, cell] of row) {
        const id = `${index},${r},${c}`, written = cell.gone ? undefined : cell, now = data.cell(r, c), edits = sheet.edits.get(r) ?? new Map();
        if (now === written) { edits.delete(c); book.original.delete(id); } else { edits.set(c, now ?? { t: 'z', gone: true }); book.original.set(id, written); }
        if (edits.size) sheet.edits.set(r, edits); else sheet.edits.delete(r);
      }
    });
    saving = null;
    dirty();
  }

  /** 文本表格由原生端改动后（撤销、增删行列、外部修改）替换其中几行 */
  function patch({ from, count, rows, columns, select }) {
    const data = source(), size = [data.rowCount, data.colCount];
    grid.cancel();
    data.lines = [...data.lines.slice(0, from), ...rows, ...data.lines.slice(from + count)];
    if (columns !== data.usedCols) data.widths = [];
    data.usedCols = columns; data.cache.clear();
    if (grid.filtering?.columns.size) {
      // 撤销可能让选区上方的行重新出现。行数没变时，按原数据行号恢复选区。
      const keep = count === rows.length && !select ? [grid.rowOf(grid.selection.r)] : null;
      applyFilter(keep);
    } else if (size[0] !== data.rowCount || size[1] !== data.colCount) grid.build();
    if (select) grid.select(...select); else if (!grid.view && from < data.usedRows) grid.reveal(Math.min(from, data.usedRows - 1), grid.selection.c);
    grid.refresh();
    refreshFind();
    report();
  }

  // ---- 复制、粘贴与导出 ----

  /** 选中区域里有内容的部分，按界面上的行 */
  function picked() {
    const { top, left, bottom, right } = grid.selection, data = source(), rows = [];
    const lastRow = Math.min(bottom, grid.view ? grid.view.length - 1 : data.usedRows - 1), lastCol = Math.min(right, data.usedCols - 1);
    for (let r = top; r <= lastRow; r++) {
      const row = [], end = grid.selectedRight(r, lastCol);
      if (end < 0) continue;
      for (let c = left; c <= end; c++) row.push(data.text(grid.rowOf(r), c));
      rows.push(row);
    }
    return rows;
  }
  const quoted = (text, separator) => (/["\r\n]/.test(text) || text.includes(separator) ? `"${text.replace(/"/g, '""')}"` : text);
  const copyText = () => picked().map((row) => row.map((text) => quoted(text, '\t')).join('\t')).join('\n');

  function copyMarkdown() {
    const rows = picked();
    if (!rows.length || !rows[0].length) return '';
    // Markdown 用表头决定列数。只补空白，不读取短行右侧未选中的原值。
    const width = rows.reduce((max, row) => Math.max(max, row.length), 0);
    for (const row of rows) while (row.length < width) row.push('');
    const line = (row) => `| ${row.map((text) => text.trim().replace(/\\/g, '\\\\').replace(/\|/g, '\\|').replace(/\s*\r?\n\s*/g, '<br>')).join(' | ')} |`;
    return [line(rows[0]), `| ${rows[0].map((_, c) => (rows.length > 1 && rows.slice(1).every((row) => NUMBER.test(row[c])) && rows.slice(1).some((row) => row[c]) ? '---:' : '---')).join(' | ')} |`, ...rows.slice(1).map(line)].join('\n') + '\n';
  }

  /** 剪贴板里的表格：制表符分列，带引号的格子可以有换行 */
  function parseText(text) {
    const rows = [[]];
    let i = 0;
    text = text.replace(/\r\n?/g, '\n').replace(/\n$/, '');
    while (i <= text.length) {
      let value = '', end;
      const close = text[i] === '"' ? /"(?:[^"]|"")*"(?=\t|\n|$)/y : null;
      if (close) close.lastIndex = i;
      const found = close?.exec(text);
      if (found) { value = found[0].slice(1, -1).replace(/""/g, '"'); end = i + found[0].length; } else { end = i; while (end < text.length && text[end] !== '\t' && text[end] !== '\n') end++; value = text.slice(i, end); }
      rows.at(-1).push(value);
      if (text[end] === '\n') rows.push([]);
      i = end + 1;
    }
    return rows;
  }

  function paste(text) {
    if (readonly) { post('blocked'); return; }
    const rows = parseText(text), { top, left, bottom, right } = grid.selection, edits = [];
    const fill = rows.length === 1 && rows[0].length === 1;
    if (fill) {
      for (let r = top; r <= bottom; r++) {
        const end = grid.selectedRight(r, right);
        for (let c = left; c <= end; c++) edits.push([grid.rowOf(r), c, rows[0][0]]);
      }
    } else {
      let r = top;
      for (const row of rows) {
        while ((!grid.view || r < grid.view.length) && source().rowHeight(grid.rowOf(r)) === 0) r++;
        if (grid.view && r >= grid.view.length) break;
        const target = grid.rowOf(r++);
        row.forEach((value, k) => edits.push([target, left + k, value]));
      }
    }
    // 被拒绝的粘贴不能扩大选区，否则下一次删除会连带清空未修改的单元格。
    if (!edit(edits)) return;
    if (!fill) {
      // 扩列可能重建视图。用本次确实写过的数据行确定选区，不再沿用旧的屏幕坐标。
      const first = grid.view ? grid.view.indexOf(edits[0][0]) : edits[0][0];
      const last = grid.view ? grid.view.indexOf(edits.at(-1)[0]) : edits.at(-1)[0];
      const end = edits.reduce((max, [, c]) => Math.max(max, c), left);
      if (first >= 0 && last >= first && last < grid.rows.count && end < grid.cols.count) {
        const short = new Map();
        for (let i = 0; i < edits.length; i++) {
          const [row, column] = edits[i];
          if (column < end && edits[i + 1]?.[0] !== row) short.set(row, column);
        }
        grid.select(first, left, last, end, false, short.size ? short : null);
      }
    }
  }

  addEventListener('copy', (event) => { if (grid?.editing || panel) return; event.preventDefault(); event.clipboardData.setData('text/plain', copyText()); });
  addEventListener('cut', (event) => { if (grid?.editing || panel) return; event.preventDefault(); event.clipboardData.setData('text/plain', copyText()); if (readonly) post('blocked'); else grid.clear(); });
  addEventListener('paste', (event) => {
    if (grid?.editing || panel) return;
    event.preventDefault();
    // 图片等不带纯文本的剪贴板也会返回空字符串，不能把它当成清空选区。
    if (event.clipboardData?.types.includes('text/plain')) paste(event.clipboardData.getData('text/plain'));
  });
  // 没在输入时，撤销针对整张表而不是编辑框
  addEventListener('keydown', (event) => {
    // 保存、关闭窗口或退出前写入正在输入的内容
    if (event.metaKey && grid?.editing && ['s', 'w', 'q'].includes(event.key.toLowerCase())) { grid.commit(); return; }
    if (!event.metaKey || grid?.editing || panel) return;
    const letter = event.key.toLowerCase();
    if (letter === 'z') { event.preventDefault(); post(event.shiftKey ? 'redo' : 'undo'); } else if (letter === 'a') { event.preventDefault(); grid.selectAll(); }
  }, true);

  const shown = () => { const data = source(); return matchingRows() ?? Array.from({ length: data.usedRows }, (_, r) => r); };
  const csv = () => { const data = source(); return shown().map((r) => { const row = []; for (let c = 0; c < data.usedCols; c++) row.push(quoted(data.text(r, c), ',')); return row.join(','); }).join('\r\n') + '\r\n'; };

  /** 导出 PDF 用的内容。单元格拼成长文字传递，几十万格也不慢 */
  function pages() {
    const data = source(), rows = shown().filter((r) => data.rowHeight(r) !== 0), columns = [], styles = [], numbers = new Map();
    for (let c = 0; c < data.usedCols; c++) if (grid.cols.size(c)) columns.push(c);
    const look = (style) => {
      if (!style) return '';
      if (!numbers.has(style)) { numbers.set(style, styles.length); styles.push(style); }
      return numbers.get(style);
    };
    const at = new Map(columns.map((c, i) => [c, i])), line = new Map(rows.map((r, i) => [r, i]));
    // 隐藏的行不画，合并区域的高度只算看得见的行
    const tall = (from, to) => { let count = 0; for (let r = from; r <= Math.min(to, rows.at(-1)); r++) if (line.has(r)) count++; return count; };
    const merges = (grid.view ? [] : data.merges).map(({ s, e }) => [line.get(s.r), at.get(s.c), tall(s.r, e.r), columns.filter((c) => s.c <= c && c <= e.c).length]).filter(([r, c, h, w]) => r !== undefined && c !== undefined && h > 0 && w > 0);
    const looks = rows.map((r) => columns.map((c) => look(data.style(r, c))).join(',')).join(';');
    return {
      looks, widths: columns.map((c) => grid.cols.size(c)), head: Math.min(rows.length - 1, Math.max(1, grid.data.freeze[0])), styles: JSON.stringify(styles), merges,
      heights: rows.map((r) => data.rowHeight(r) ?? 0), text: rows.map((r) => columns.map((c) => data.text(r, c).replace(/[\x1e\x1f]/g, ' ')).join('\x1f')).join('\x1e'),
    };
  }

  return { load, show, theme, freeze, filter, find, step, clearFind: () => { search = { query: '', hits: [], index: -1 }; grid.marks = null; grid.paint(); grid.focus(); }, undo, redo, save, saved, patch, copyMarkdown, copyText, paste, csv, pages, commit: () => grid?.commit(), get grid() { return grid; }, parseText };
})();
