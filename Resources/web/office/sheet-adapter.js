/* 渲染库的适配层：页面只用 SpreadsheetAdapter 的方法，换渲染库时只改这个文件。
   目前用 x-spreadsheet 提供选区、滚动条和行列拖动。它绘制时逐行累加高度、整行跳着滚动，也没有深色模式，
   几万行会卡，所以单元格由这里绘制；它的编辑框接不住中文输入法的第一个字母，编辑也在这里处理

   数据源 source：{ rowCount, colCount, usedCols, text(r, c), input(r, c), style(r, c), merges, colWidth(c), rowHeight(r), freeze }
   事件 events：select()、edit([[r, c, text]…])、blocked()、scroll()、filter(c, rect)、menu(x, y)、editing(on)、typing(on) */
window.SpreadsheetAdapter = (() => {
  const ROW = 24, HEAD = 24, INDEX = 54, FONT = '-apple-system, "PingFang SC", sans-serif';

  /** 一个方向上的尺寸：下标和像素位置互相换算 */
  class Axis {
    constructor(count, size) { this.count = count; this.source = size; this.custom = new Map(); this.sums = null; }
    size(i) { return this.custom.get(i) ?? this.source(i); }
    set(i, value) { this.custom.set(i, value); this.sums = null; }
    offset(i) {
      if (!this.sums) {
        this.sums = new Float64Array(this.count + 1);
        for (let k = 0; k < this.count; k++) this.sums[k + 1] = this.sums[k] + this.size(k);
      }
      return this.sums[Math.max(0, Math.min(i, this.count))];
    }
    at(position) {
      this.offset(0);
      let low = 0, high = this.count;
      while (low < high) { const middle = (low + high) >> 1; if (this.sums[middle + 1] <= position) low = middle + 1; else high = middle; }
      return low;
    }
  }

  const luminance = (hex) => { const n = parseInt(hex.slice(1), 16); return (0.299 * (n >> 16 & 255) + 0.587 * (n >> 8 & 255) + 0.114 * (n & 255)) / 255; };
  const lighten = (hex) => { const n = parseInt(hex.slice(1), 16), mix = (v) => Math.round(v + (255 - v) * 0.55); return `rgb(${mix(n >> 16 & 255)}, ${mix(n >> 8 & 255)}, ${mix(n & 255)})`; };

  return class {
    constructor(root, events) {
      this.root = root; this.events = events; this.readonly = true; this.filtering = null; this.marks = null; this.view = null;
      this.xs = x_spreadsheet(root, {
        mode: 'read', showToolbar: false, showBottomBar: false, showContextmenu: false, view: { width: () => root.clientWidth, height: () => root.clientHeight },
        row: { len: 1, height: HEAD }, col: { len: 1, width: 100, indexWidth: INDEX, minWidth: 36 },
      });
      this.sheet = this.xs.sheet;
      this.canvas = this.sheet.tableEl.el;
      this.context = this.canvas.getContext('2d');
      this.sheet.table = { render: () => this.paint(), resetData: () => this.paint() };
      this.sheet.selector.br.useHideInput = false; // 它会抢走编辑框的焦点
      Object.defineProperty(this.sheet, 'focusing', { get: () => false, set() {} }); // 键盘由这里处理
      const selected = () => { this.pastedEnds = null; this.commit(); this.place(); this.focus(); events.select(); };
      this.sheet.on('cell-selected', selected).on('cells-selected', selected);
      this.colors = {};
      this.makeEditor();
      this.listen();
    }

    // ---- 载入 ----

    load(source, { readonly, freeze = source.freeze ?? [0, 0] }) {
      this.cancel();
      Object.assign(this, { source, readonly, view: null, filtering: null, pastedEnds: null });
      this.editor.readOnly = readonly;
      this.build(freeze);
      this.select(0, 0);
    }

    /** 换数据、筛选或增减行列后重建。选区和滚动位置尽量保持 */
    build(freeze = this.data.freeze, previousView = this.view) {
      const { source, view } = this, before = this.data;
      this.rows = new Axis(view ? view.length : source.rowCount, (i) => source.rowHeight(view ? view[i] : i) ?? ROW);
      this.cols = new Axis(source.colCount, (i) => source.colWidth(i));
      const { rows, cols } = this;
      this.merges = view ? [] : source.merges;
      this.xs.loadData([{ name: 's', rows: { len: rows.count }, cols: { len: cols.count }, merges: this.merges.map(({ s, e }) => XLSX.utils.encode_range(s, e)) }]);
      const data = this.data = this.xs.datas[0];
      data.freeze = [Math.min(freeze[0], rows.count), Math.min(freeze[1], cols.count)];
      const corner = new Map(this.merges.map(({ s, e }) => [`${s.r},${s.c}`, { merge: [e.r - s.r, e.c - s.c] }]));
      Object.assign(data.rows, { getHeight: (i) => rows.size(i), sumHeight: (a, b) => Math.max(0, rows.offset(b) - rows.offset(a)), totalHeight: () => rows.offset(rows.count), isHide: () => false, setHeight: (i, v) => rows.set(i, v), getCell: (r, c) => corner.get(`${r},${c}`) ?? null });
      Object.assign(data.cols, { getWidth: (i) => cols.size(i), sumWidth: (a, b) => Math.max(0, cols.offset(b) - cols.offset(a)), totalWidth: () => cols.offset(cols.count), isHide: () => false, setWidth: (i, v) => cols.set(i, v) });
      data.scrollx = (x, done) => { if (data.scroll.x !== x) { data.scroll.x = x; done(); this.scrolled(); } };
      data.scrolly = (y, done) => { if (data.scroll.y !== y) { data.scroll.y = y; done(); this.scrolled(); } };
      data.getCellRectByXY = (x, y) => this.hit(x, y);
      this.sheet.resetData(data);
      this.sheet.reload();
      if (before?.selector && rows.count && cols.count) {
        const { ri, ci, range } = before.selector;
        // 反向框选时锚点在下方或右侧，不能把结束位置也设成同一格。
        const endRow = ri === range.eri ? range.sri : range.eri, endCol = ci === range.eci ? range.sci : range.eci;
        const [first, last] = this.restoreRows(previousView, ri, endRow);
        this.select(first, Math.min(ci, cols.count - 1), last, Math.min(endCol, cols.count - 1), false, this.pastedEnds);
        this.scrollTo(before.scroll.x, before.scroll.y);
      }
    }

    // 筛选、撤销和取消筛选都按数据行恢复选区。矩形中若会夹入未选中的行，只保留锚点所在行。
    restoreRows(previous, start, end) {
      const clamp = i => Math.max(0, Math.min(i, this.rows.count - 1));
      if (previous === this.view) return [clamp(start), clamp(end)];
      const oldRow = i => previous ? previous[i] : i;
      const map = i => this.view ? this.view.indexOf(oldRow(i)) : oldRow(i);
      const first = map(start), last = map(end);
      if (!(first >= 0)) {
        const fallback = last >= 0 ? clamp(last) : clamp(start);
        return [fallback, fallback];
      }
      if (!(last >= 0)) return [clamp(first), clamp(first)];
      if (previous && start !== end) {
        const step = Math.sign(end - start);
        for (let i = start, j = first; j !== last; i += step, j += step) {
          if (i === end || oldRow(i + step) !== this.rowOf(j + step)) return [first, first];
        }
      }
      return [clamp(first), clamp(last)];
    }

    refresh() { this.sheet.reload(); this.place(); }
    setFreeze(freeze) { this.data.freeze = [Math.min(freeze[0], this.rows.count), Math.min(freeze[1], this.cols.count)]; this.refresh(); }
    /** 只显示这些行；null 恢复全部 */
    setRows(view) {
      const previous = this.view;
      this.view = view;
      this.build(this.data.freeze, previous);
    }
    rowOf(r) { return this.view ? this.view[r] : r; }

    // ---- 选区和滚动 ----

    /** 界面上的行号，筛选后与原行号不同 */
    get selection() { const { ri, ci, range } = this.data.selector; return { r: ri, c: ci, top: range.sri, left: range.sci, bottom: range.eri, right: range.eci }; }

    // 不等宽粘贴形成的外框可能包含未写入的格。按原数据行记录短行的末列，主动重选时解除。
    selectedRight(r, right) {
      if (this.source.rowHeight(this.rowOf(r)) === 0) return -1;
      return Math.min(right, this.pastedEnds?.get(this.rowOf(r)) ?? right);
    }

    select(r, c, r2 = r, c2 = c, reveal = true, pastedEnds = null) {
      if (!this.rows.count || !this.cols.count) return;
      const { selector } = this.sheet;
      selector.set(r, c);
      if (r2 !== r || c2 !== c) selector.setEnd(r2, c2, false);
      this.pastedEnds = pastedEnds;
      if (reveal) this.reveal(r, c);
      this.paint(); this.place(); this.events.select();
    }

    reveal(r, c) {
      const { x, y } = this.data.scroll, [fr, fc] = this.data.freeze;
      const width = this.root.clientWidth - INDEX - 16, height = this.root.clientHeight - HEAD - 16;
      const top = this.rows.offset(r), left = this.cols.offset(c), bottom = top + this.rows.size(r), right = left + this.cols.size(c);
      const fit = (scroll, start, end, frozen, room) => start - scroll < frozen ? start - frozen : end - scroll > room ? Math.min(start - frozen, end - room) : scroll;
      this.scrollTo(c < fc ? x : fit(x, left, right, this.cols.offset(fc), width), r < fr ? y : fit(y, top, bottom, this.rows.offset(fr), height));
    }

    scrollTo(x, y) {
      const { horizontalScrollbar: h, verticalScrollbar: v } = this.sheet;
      h.el.el.scrollLeft = x; v.el.el.scrollTop = y;
      // 页面在后台时滚动事件会推迟，直接生效
      h.moveFn(h.el.el.scrollLeft); v.moveFn(v.el.el.scrollTop);
    }

    scrolled() { this.place(); this.events.scroll(); }
    get scroll() { return { x: this.data.scroll.x, y: this.data.scroll.y }; }

    hit(x, y) {
      const { rows, cols, data } = this, [fr, fc] = data.freeze;
      const pick = (axis, at, head, frozen, scroll) => {
        if (at < head) return [-1, 0, head];
        const inside = at - head < axis.offset(frozen) ? 0 : scroll;
        const i = Math.min(axis.at(at - head + inside), axis.count - 1);
        return [i, head + axis.offset(i) - inside, axis.size(i)];
      };
      let [ri, top, height] = pick(rows, y, HEAD, fr, data.scroll.y), [ci, left, width] = pick(cols, x, INDEX, fc, data.scroll.x);
      const merge = ri >= 0 && ci >= 0 && this.mergeAt(ri, ci);
      if (merge) { ri = merge.s.r; ci = merge.s.c; }
      return { ri, ci, left, top, width, height };
    }
    mergeAt(r, c) { return this.merges.find(({ s, e }) => s.r <= r && r <= e.r && s.c <= c && c <= e.c); }

    // ---- 绘制 ----

    theme(colors) { this.colors = colors; if (this.data) this.paint(); }

    paint() {
      const { canvas, context: g, rows, cols, data, colors } = this;
      if (!data || !rows) return;
      const width = this.root.clientWidth, height = this.root.clientHeight, ratio = window.devicePixelRatio || 1;
      if (canvas.width !== Math.round(width * ratio) || canvas.height !== Math.round(height * ratio)) { canvas.width = Math.round(width * ratio); canvas.height = Math.round(height * ratio); }
      Object.assign(canvas.style, { width: `${width}px`, height: `${height}px` });
      g.setTransform(ratio, 0, 0, ratio, 0, 0);
      g.fillStyle = colors.paper; g.fillRect(0, 0, width, height);
      const [fr, fc] = data.freeze, { x, y } = data.scroll;
      const span = (axis, frozen, scroll, room) => [[0, frozen, 0], [axis.at(axis.offset(frozen) + scroll), Math.min(axis.count, axis.at(scroll + room) + 1), scroll]];
      const [topRows, bodyRows] = span(rows, fr, y, height - HEAD), [leftCols, bodyCols] = span(cols, fc, x, width - INDEX);
      const fx = INDEX + cols.offset(fc), fy = HEAD + rows.offset(fr);
      this.area(bodyRows, bodyCols, [fx, fy, width - fx, height - fy]);
      if (fr) this.area(topRows, bodyCols, [fx, HEAD, width - fx, fy - HEAD]);
      if (fc) this.area(bodyRows, leftCols, [INDEX, fy, fx - INDEX, height - fy]);
      if (fr && fc) this.area(topRows, leftCols, [INDEX, HEAD, fx - INDEX, fy - HEAD]);

      // 行号和列标
      const range = data.selector.range;
      g.font = `11px ${FONT}`; g.textAlign = 'center'; g.textBaseline = 'middle';
      g.fillStyle = colors.head; g.fillRect(0, 0, width, HEAD); g.fillRect(0, 0, INDEX, height);
      const header = (axis, [from, to, scroll], clip, label, box) => {
        g.save(); g.beginPath(); g.rect(...clip); g.clip();
        for (let i = from; i < to; i++) {
          const size = axis.size(i);
          if (!size) continue;
          const [bx, by, w, h, on] = box(i, axis.offset(i) - scroll, size);
          if (on) { g.fillStyle = colors.headOn; g.fillRect(bx, by, w, h); }
          g.fillStyle = colors.line; if (w === INDEX) g.fillRect(bx, by + h - 1, w, 1); else g.fillRect(bx + w - 1, by, 1, h);
          g.fillStyle = on ? colors.accent : colors.dim; g.fillText(label(i), bx + w / 2, by + h / 2 + 0.5);
        }
        g.restore();
      };
      const rowBox = (i, at, size) => [0, HEAD + at, INDEX, size, range.sri <= i && i <= range.eri], colBox = (i, at, size) => [INDEX + at, 0, size, HEAD, range.sci <= i && i <= range.eci];
      const number = (i) => this.rowOf(i) + 1, letter = (i) => XLSX.utils.encode_col(i);
      header(rows, bodyRows, [0, fy, INDEX, height - fy], number, rowBox); header(rows, topRows, [0, HEAD, INDEX, fy - HEAD], number, rowBox);
      header(cols, bodyCols, [fx, 0, width - fx, HEAD], letter, colBox); header(cols, leftCols, [INDEX, 0, fx - INDEX, HEAD], letter, colBox);
      g.fillStyle = colors.head; g.fillRect(0, 0, INDEX, HEAD);
      g.fillStyle = colors.edge; g.fillRect(0, HEAD - 1, width, 1); g.fillRect(INDEX - 1, 0, 1, height);
      if (fr) g.fillRect(INDEX, fy - 1, width, 1);
      if (fc) g.fillRect(fx - 1, HEAD, 1, height);
    }

    area([r0, r1, sy], [c0, c1, sx], clip) {
      const { context: g, rows, cols, colors, source } = this;
      if (r0 >= r1 || c0 >= c1 || clip[2] <= 0 || clip[3] <= 0) return;
      const X = (c) => INDEX + cols.offset(c) - sx, Y = (r) => HEAD + rows.offset(r) - sy;
      g.save(); g.beginPath(); g.rect(...clip); g.clip();
      g.fillStyle = colors.line;
      for (let r = r0; r < r1; r++) g.fillRect(X(c0), Y(r + 1) - 1, X(c1) - X(c0), 1);
      for (let c = c0; c < c1; c++) g.fillRect(X(c + 1) - 1, Y(r0), 1, Y(r1) - Y(r0));

      const merges = this.merges.filter(({ s, e }) => s.r < r1 && e.r >= r0 && s.c < c1 && e.c >= c0);
      const covered = (r, c) => merges.some(({ s, e }) => s.r <= r && r <= e.r && s.c <= c && c <= e.c);
      const boxes = merges.map(({ s, e }) => [s.r, s.c, X(s.c), Y(s.r), X(e.c + 1) - X(s.c), Y(e.r + 1) - Y(s.r), true]);
      for (let r = r0; r < r1; r++) {
        if (!rows.size(r)) continue;
        for (let c = c0; c < c1; c++) if (cols.size(c) && !(merges.length && covered(r, c))) boxes.push([r, c, X(c), Y(r), cols.size(c), rows.size(r), false]);
        // 左侧屏幕外的长文字可能伸进来
        for (let c = c0 - 1; c >= Math.max(0, c0 - 12); c--) if (source.text(this.rowOf(r), c) !== '') { boxes.push([r, c, X(c), Y(r), cols.size(c), rows.size(r), false]); break; }
      }
      const items = boxes.map((box) => ({ box, style: source.style(this.rowOf(box[0]), box[1]) ?? {}, text: source.text(this.rowOf(box[0]), box[1]) }));
      for (const { box: [r, c, x, y, w, h, merged], style } of items) {
        const mark = this.marks?.has(`${this.rowOf(r)},${c}`);
        if (!style.fill && !merged && !mark) continue;
        g.fillStyle = style.fill ?? colors.paper; g.fillRect(x, y, w - (style.fill ? 0 : 1), h - (style.fill ? 0 : 1));
        if (mark) { g.fillStyle = colors.mark; g.fillRect(x, y, w - 1, h - 1); }
      }
      for (const item of items) if (item.text !== '') this.text(item, covered);
      for (const { box: [, , x, y, w, h], style: { border } } of items) if (border) this.borders(border, x, y, w, h);
      if (this.filtering && r0 <= this.filtering.row && this.filtering.row < r1) for (let c = c0; c < Math.min(c1, source.usedCols); c++) this.button(c, X(c + 1), Y(this.filtering.row), rows.size(this.filtering.row));
      g.restore();
    }

    text({ box: [r, c, x, y, w, h, merged], style, text }, covered) {
      const { context: g, colors, cols, source } = this;
      const size = Math.min(72, style.size ? style.size * 4 / 3 : 13), align = { right: 'right', center: 'center', centerContinuous: 'center' }[style.align] ?? 'left';
      g.font = `${style.italic ? 'italic ' : ''}${style.bold ? '600 ' : ''}${size}px ${style.font ? `"${style.font.replace(/["\\]/g, '')}", ` : ''}${FONT}`;
      g.textAlign = align; g.textBaseline = 'middle';
      g.fillStyle = style.fill ? style.color ?? (luminance(style.fill) > 0.5 ? '#1d1d1f' : '#ffffff') : !style.color ? colors.ink : colors.dark && luminance(style.color) < 0.45 ? lighten(style.color) : style.color;
      const pad = 6, room = w - pad * 2;
      // 数字放不下时不能只显示一部分，否则会看错，与 Excel 一样用 # 占位
      if (style.number && !style.wrap && g.measureText(text).width > w - 6) text = '#'.repeat(Math.max(1, Math.floor(room / g.measureText('#').width)));
      let lines;
      if (style.wrap) {
        lines = [];
        for (const part of text.split('\n')) {
          let line = '';
          for (const char of part) { if (line && g.measureText(line + char).width > room) { lines.push(line); line = char; if (lines.length > 200) break; } else line += char; }
          lines.push(line);
        }
      } else lines = [text.length > 2000 ? text.slice(0, 2000) : text].map((line) => line.replace(/\s*\n\s*/g, ' '));
      let right = x + w;
      if (align === 'left' && !style.wrap && !merged && !style.number) {
        // 放不下时伸进右边的空格子
        const wide = g.measureText(lines[0]).width + pad;
        for (let next = c + 1; x + wide > right && next < cols.count && source.text(this.rowOf(r), next) === '' && !covered(r, next); next++) right += cols.size(next);
      }
      const height = size * 1.35, total = lines.length * height;
      const start = style.wrap && total > h ? y + 2 : style.valign === 'top' ? y + 2 : style.valign === 'bottom' ? y + h - total - 2 : y + (h - total) / 2;
      const at = align === 'right' ? x + w - pad : align === 'center' ? x + w / 2 : x + pad;
      g.save(); g.beginPath(); g.rect(x + 1, y, right - x - 3, h - 1); g.clip();
      lines.forEach((line, i) => {
        const middle = start + height * (i + 0.5);
        g.fillText(line, at, middle);
        if (!style.underline && !style.strike) return;
        const wide = g.measureText(line).width, from = align === 'right' ? at - wide : align === 'center' ? at - wide / 2 : at;
        if (style.underline) g.fillRect(from, middle + size * 0.5, wide, 1);
        if (style.strike) g.fillRect(from, middle, wide, 1);
      });
      g.restore();
    }

    borders(border, x, y, w, h) {
      const { context: g, colors } = this;
      for (const [side, { style, color }] of Object.entries(border)) {
        const thick = /thick|double/.test(style) ? 3 : /medium|slant/i.test(style) ? 2 : 1;
        g.strokeStyle = !color || colors.dark && luminance(color) < 0.45 ? colors.ink : color;
        g.lineWidth = thick; g.setLineDash(/dash/i.test(style) ? [4, 2] : /dot|hair/.test(style) ? [1, 1] : []);
        g.beginPath();
        const line = { top: [x - 1, y - 0.5, x + w, y - 0.5], bottom: [x - 1, y + h - 0.5, x + w, y + h - 0.5], left: [x - 0.5, y - 1, x - 0.5, y + h], right: [x + w - 0.5, y - 1, x + w - 0.5, y + h] }[side];
        g.moveTo(line[0], line[1]); g.lineTo(line[2], line[3]); g.stroke();
      }
      g.setLineDash([]);
    }

    button(c, right, y, h) {
      const { context: g, colors } = this, on = this.filtering.columns.has(c), x = right - 20, top = y + (h - 16) / 2;
      g.fillStyle = on ? colors.accent : colors.head; g.beginPath(); g.roundRect(x, top, 16, 16, 4); g.fill();
      g.fillStyle = on ? '#fff' : colors.dim; g.beginPath(); g.moveTo(x + 4, top + 5); g.lineTo(x + 12, top + 5); g.lineTo(x + 9, top + 9); g.lineTo(x + 9, top + 12); g.lineTo(x + 7, top + 12); g.lineTo(x + 7, top + 9); g.closePath(); g.fill();
    }

    // ---- 编辑 ----

    /** 编辑框始终在当前格上并持有焦点，输入法从第一个字母起就能组字；没有输入时透明 */
    makeEditor() {
      const editor = this.editor = document.createElement('textarea');
      editor.className = 'cell-editor'; editor.spellcheck = false; editor.setAttribute('aria-label', '单元格内容');
      this.root.append(editor);
      editor.addEventListener('compositionstart', () => this.begin('type'));
      editor.addEventListener('input', () => { this.begin('type'); this.grow(); this.changed(true); });
      editor.addEventListener('blur', () => { if (this.editing) this.commit(); });
    }
    focus() { this.editor.focus({ preventScroll: true }); }

    begin(mode) {
      if (this.editing || this.readonly) return;
      const { r, c } = this.selection;
      // 输入过程中筛选可能重新排列可见行。写回始终使用开始编辑时的原始行号。
      this.editing = { r, c, mode, row: this.rowOf(r) };
      this.editor.classList.add('on');
      if (mode === 'edit') { this.editor.value = this.source.input(this.rowOf(r), c); this.editor.select(); this.editor.selectionStart = this.editor.value.length; }
      this.reveal(r, c); this.place(); this.grow(); this.events.editing(true);
    }
    /** 有还没写入的输入 */
    changed(on) { if (this.unsaved !== on) { this.unsaved = on; this.events.typing(on); } }
    end() { this.changed(false); this.editing = null; this.editor.value = ''; this.editor.classList.remove('on'); this.place(); this.focus(); this.events.editing(false); }
    cancel() { if (this.editing) this.end(); }
    /** 写入修改。内容没变时什么也不做 */
    commit() {
      if (!this.editing) return;
      const { row, c } = this.editing, value = this.editor.value.replace(/\r\n?/g, '\n');
      this.end();
      if (value !== this.source.input(row, c)) this.events.edit([[row, c, value]]);
    }

    /** 编辑框跟着单元格 */
    place() {
      if (!this.data || !this.rows.count) return;
      const { left, top, width, height } = this.data.getSelectedRect(), { r, c } = this.editing ?? this.selection;
      const one = this.mergeAt(r, c) ? { left, top, width, height } : { left: this.cols.offset(c) - (c < this.data.freeze[1] ? 0 : this.data.scroll.x), top: this.rows.offset(r) - (r < this.data.freeze[0] ? 0 : this.data.scroll.y), width: this.cols.size(c), height: this.rows.size(r) };
      Object.assign(this.editor.style, { left: `${INDEX + one.left - 1}px`, top: `${HEAD + one.top - 1}px`, minWidth: `${one.width + 1}px`, minHeight: `${one.height + 1}px` });
      if (!this.editing) Object.assign(this.editor.style, { width: '', height: '' });
    }
    grow() {
      const { editor } = this;
      if (!this.editing) return;
      Object.assign(editor.style, { width: '0', height: '0' });
      editor.style.width = `${Math.min(420, editor.scrollWidth + 14)}px`;
      editor.style.height = `${Math.min(240, editor.scrollHeight + 2)}px`;
    }

    listen() {
      const { root, editor, events } = this;
      const point = (event) => { const box = root.getBoundingClientRect(); return [event.clientX - box.left, event.clientY - box.top]; };
      root.addEventListener('wheel', (event) => {
        event.preventDefault(); event.stopPropagation();
        const { x, y } = this.scroll;
        this.scrollTo(x + event.deltaX, y + event.deltaY);
      }, { capture: true, passive: false });
      root.addEventListener('mousedown', (event) => {
        if (event.target === editor || !this.data) return;
        const [x, y] = point(event), { ri, ci, left, width } = this.hit(x, y);
        if (event.target.closest('.x-spreadsheet-scrollbar, .x-spreadsheet-resizer')) return;
        this.commit();
        if (event.button === 2 || event.ctrlKey) {
          event.preventDefault(); event.stopPropagation();
          const { top, bottom, left: l, right } = this.selection;
          if (!(top <= ri && ri <= bottom && l <= ci && ci <= right)) this.pick(ri, ci);
          events.menu(event.clientX, event.clientY);
          return;
        }
        if (ri < 0 && ci < 0) { event.preventDefault(); event.stopPropagation(); this.selectAll(); return; }
        if (this.filtering?.row === ri && ci >= 0 && x > left + width - 22) { event.preventDefault(); event.stopPropagation(); events.filter(ci, { left: left + width - 22, top: y }); return; }
        if (event.detail === 2 && ri >= 0 && ci >= 0) { event.preventDefault(); event.stopPropagation(); this.readonly ? events.blocked() : this.begin('edit'); return; }
        event.preventDefault(); // 焦点留在编辑框
      }, true);
      // 拖选到边缘时继续滚动
      root.addEventListener('mousemove', (event) => {
        if (event.buttons !== 1 || this.editing || !event.target.closest('.x-spreadsheet-overlayer')) return;
        const [x, y] = point(event), edge = (at, low, high) => at > high - 24 ? 18 : at < low + 12 ? -18 : 0;
        const dx = edge(x, INDEX, root.clientWidth - 14), dy = edge(y, HEAD, root.clientHeight - 14);
        if (dx || dy) this.scrollTo(this.scroll.x + dx, this.scroll.y + dy);
      });
      editor.addEventListener('keydown', (event) => this.key(event));
      for (const type of ['beforecopy', 'beforecut', 'beforepaste']) editor.addEventListener(type, (event) => { if (!this.editing) event.preventDefault(); });
      new ResizeObserver(() => { if (this.data && root.clientWidth) this.refresh(); }).observe(root);
    }

    pick(r, c) { r < 0 ? this.select(0, c, this.rows.count - 1, c, false) : c < 0 ? this.select(r, 0, r, this.cols.count - 1, false) : this.select(r, c); }
    selectAll() { this.select(0, 0, this.rows.count - 1, this.cols.count - 1, false); }

    key(event) {
      if (event.isComposing || event.keyCode === 229) return;
      const { key, shiftKey, metaKey, altKey, ctrlKey } = event, { editing } = this;
      const arrow = { ArrowUp: [-1, 0], ArrowDown: [1, 0], ArrowLeft: [0, -1], ArrowRight: [0, 1] }[key];
      const move = (dr, dc) => { this.commit(); this.move(dr, dc); };
      const done = () => { event.preventDefault(); event.stopPropagation(); };
      if (editing) {
        if (key === 'Escape') { done(); this.cancel(); }
        else if (key === 'Enter' && (altKey || ctrlKey)) { done(); insert(this.editor, '\n'); this.grow(); }
        else if (key === 'Enter') { done(); move(shiftKey ? -1 : 1, 0); }
        else if (key === 'Tab') { done(); move(0, shiftKey ? -1 : 1); }
        else if (arrow && editing.mode === 'type' && !metaKey && !shiftKey && !altKey) { done(); move(...arrow); }
        return;
      }
      if (arrow) { done(); this.move(...arrow, shiftKey, metaKey); return; }
      if (metaKey || ctrlKey) return; // 其余快捷键交给菜单
      const page = Math.max(1, Math.floor((this.root.clientHeight - HEAD) / ROW) - 2);
      if (key === 'Enter') { done(); this.move(shiftKey ? -1 : 1, 0); }
      else if (key === 'Tab') { done(); this.move(0, shiftKey ? -1 : 1); }
      else if (key === 'PageDown' || key === 'PageUp') { done(); this.move(key === 'PageDown' ? page : -page, 0, shiftKey); }
      else if (key === 'Home' || key === 'End') { done(); this.move(0, key === 'Home' ? -Infinity : Infinity, shiftKey); }
      else if (key === 'F2') { done(); this.readonly ? this.events.blocked() : this.begin('edit'); }
      else if (key === 'Backspace' || key === 'Delete') { done(); this.readonly ? this.events.blocked() : this.clear(); }
      else if (this.readonly && key.length === 1) { done(); this.events.blocked(); }
    }

    move(dr, dc, extend = false, far = false) {
      const { r, c, top, left, bottom, right } = this.selection, { rows, cols, source } = this;
      let [ar, ac] = extend ? [r === bottom ? top : bottom, c === right ? left : right] : [r, c];
      if (!extend && this.mergeAt(r, c)) { if (dr > 0) ar = bottom; if (dc > 0) ac = right; }
      // 按键只移动一个方向。原文件隐藏的行列和不再匹配的暂留行都不能成为落点。
      const axis = dr ? rows : cols, delta = dr || dc, dir = Math.sign(delta);
      const held = dr && !extend && this.filtering?.held?.length ? new Set(this.filtering.held) : null;
      const visible = i => axis.size(i) && !held?.has(this.rowOf(i));
      let at = dr ? ar : ac;
      const next = (start, distance) => {
        const target = Math.max(0, Math.min(axis.count - 1, start + distance));
        for (let i = target; i >= 0 && i < axis.count; i += dir) if (visible(i)) return i;
        // 翻页或跳到末尾遇到隐藏行时，在本次移动范围内找最后一个可见位置。
        for (let i = target - dir; (i - start) * dir > 0; i -= dir) if (visible(i)) return i;
        return start;
      };
      if (far && dir) {
        // 与 Excel 一样跳到连续数据的边缘
        const full = i => source.text(this.rowOf(dr ? i : ar), dr ? ac : i) !== '';
        let target = next(at, dir);
        const continuous = full(at) && full(target);
        while (target !== at && (!continuous || full(target))) {
          at = target;
          if (!continuous && full(at)) break;
          target = next(at, dir);
        }
      } else if (dir) at = next(at, delta);
      if (dr) ar = at; else ac = at;
      if (!extend) { this.select(ar, ac); return; }
      this.pastedEnds = null;
      this.sheet.selector.setEnd(ar, ac, false);
      this.reveal(ar, ac); this.paint(); this.events.select();
    }

    clear() {
      const { top, left, bottom, right } = this.selection, edits = [];
      for (let r = top; r <= bottom; r++) {
        const end = this.selectedRight(r, right);
        for (let c = left; c <= end; c++) if (this.source.input(this.rowOf(r), c) !== '') edits.push([this.rowOf(r), c, '']);
      }
      if (edits.length) this.events.edit(edits);
    }
  };

  function insert(editor, text) { editor.setRangeText(text, editor.selectionStart, editor.selectionEnd, 'end'); }
})();
