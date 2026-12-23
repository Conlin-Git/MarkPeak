/* 表格文件的读取与写回。
   SheetJS 社区版生成的文件会丢掉字体、边框、图片等，所以只用它读取；
   保存时在原文件里替换改过的单元格，其余内容原样保留 */
globalThis.Workbook = (() => {
  const decode = (bytes) => new TextDecoder().decode(bytes);
  const colName = (c) => XLSX.utils.encode_col(c);
  const unescape = (s) => s.replace(/&(?:#x([\da-f]+)|#(\d+)|(\w+));/gi, (_, hex, dec, name) =>
    name ? { lt: '<', gt: '>', amp: '&', quot: '"', apos: "'" }[name] ?? '' : String.fromCodePoint(parseInt(hex ?? dec, hex ? 16 : 10)));
  const attributes = (tag) => {
    const found = {};
    for (const [, name, a, b] of tag.matchAll(/([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g)) found[name.replace(/^.*:/, '')] = unescape(a ?? b);
    return found;
  };
  const tags = (xml, name) => Array.from(xml.matchAll(new RegExp(`<(?:\\w+:)?${name}(?=[\\s/>])[^>]*>`, 'g')), (m) => attributes(m[0]));
  const has = (xml, name) => new RegExp(`<(?:\\w+:)?${name}(?=[\\s/>])`).test(xml);

  // ---- 读取 ----

  async function open(bytes) {
    const magic = Array.from(bytes.subarray(0, 4), (b) => b.toString(16).padStart(2, '0')).join('');
    if (magic === 'd0cf11e0') return openXLS(bytes);
    if (magic.startsWith('504b')) return openZip(bytes);
    // 不少系统导出的 .xls 其实是网页或文本，中文常用国标编码
    let text;
    try { text = new TextDecoder('utf-8', { fatal: true }).decode(bytes); } catch { text = new TextDecoder('gb18030').decode(bytes); }
    return note(assemble(XLSX.read(text, { ...options, type: 'string' }), []), '文件内容其实不是 Excel 格式');
  }

  /** 格式本身不能写回，和“包含某种内容”分开说明 */
  const note = (book, text) => Object.assign(book, { note: text });

  const options = { dense: true, cellNF: true, cellStyles: true, sheetStubs: true, cellHTML: false, cellText: false };
  const read = (bytes) => XLSX.read(bytes, { ...options, type: 'array' });

  function assemble(wb, reasons, extra = () => ({})) {
    const sheets = [];
    wb.SheetNames.forEach((name, index) => {
      const ws = wb.Sheets[name];
      if (!ws || ws['!type'] === 'chart' || wb.Workbook?.Sheets?.[index]?.Hidden) return;
      sheets.push({
        name, data: ws['!data'] ?? [], merges: ws['!merges'] ?? [], edits: new Map(), locked: [], freeze: [0, 0],
        // 列宽的单位是字符，按系统字体的数字宽度换算，比 Excel 的 7 像素略宽；行高的单位是磅
        cols: (ws['!cols'] ?? []).map((c) => c && { width: c.width * 8, hidden: !!c.hidden }), rows: (ws['!rows'] ?? []).map((r) => r && { height: r.hpt * 4 / 3, hidden: !!r.hidden }), ...extra(name, index),
      });
    });
    return { sheets, reasons, styles: [], original: new Map(), date1904: !!wb.Workbook?.WBProps?.date1904 };
  }

  async function openZip(bytes) {
    const zip = await JSZip.loadAsync(bytes);
    const names = Object.keys(zip.files);
    const wb = read(bytes);
    const any = (pattern) => names.some((name) => pattern.test(name));
    const entry = Object.keys(zip.files).find((name) => /(^|\/)workbook\.xml$/.test(name));
    if (!entry) return note(assemble(wb, []), any(/workbook\.bin$/) ? 'xlsb 二进制工作簿不能直接修改' : 'OpenDocument 表格不能直接修改');

    const reasons = [];
    const flag = (found, reason) => { if (found && !reasons.includes(reason)) reasons.push(reason); };
    const workbook = await zip.file(entry).async('string');
    const folder = entry.replace(/[^/]*$/, '');
    const targets = await relations(zip, entry);
    const paths = new Map(tags(workbook, 'sheet').map((s) => [s.name, targets.get(s.id)?.path]));
    const xmls = new Map();
    for (const [name, path] of paths) if (path && zip.file(path)) xmls.set(name, await zip.file(path).async('string'));
    const sheetXML = [...xmls.values()];

    flag(any(/vbaProject\.bin$|\/macrosheets\//), '宏');
    flag(sheetXML.some((xml) => has(xml, 'f')), '公式');
    flag(any(/\/pivot(Tables|Cache)\//), '数据透视表');
    flag(any(/\/(charts|chartsheets|chartEx)\//i), '图表');
    flag(sheetXML.some((xml) => has(xml, 'conditionalFormatting')), '条件格式');
    flag(sheetXML.some((xml) => has(xml, 'sparklineGroup')), '迷你图');
    flag(any(/\/(slicers|timelines)\//), '切片器');
    flag(any(/\/(connections\.xml|queryTables\/|model\/)/), '外部数据');
    flag(any(/^_xmlsignatures\//), '数字签名');
    flag(sheetXML.some((xml) => has(xml, 'sheetProtection')) || has(workbook, 'workbookProtection') || has(workbook, 'fileSharing'), '工作表保护');
    flag(sheetXML.some((xml) => /<(?:\w+:)?c\s[^>]*\bvm=/.test(xml)), '富数据类型');

    const styleSheet = zip.file(folder + 'styles.xml');
    const book = assemble(wb, reasons, (name) => {
      const pane = tags(xmls.get(name) ?? '', 'pane')[0];
      return { path: paths.get(name), freeze: pane && /^frozen/.test(pane.state) ? [+pane.ySplit || 0, +pane.xSplit || 0] : [0, 0] };
    });
    book.styles = xlsxStyles(wb, styleSheet ? await styleSheet.async('string') : '');
    for (const sheet of book.sheets) {
      const xml = xmls.get(sheet.name);
      if (!xml || !tagStyles(xml, sheet.data, wb.Styles?.CellXf ?? [])) { flag(true, '特殊结构'); continue; }
      // 表格对象的标题行和列名必须一致，单独改单元格会让 Excel 报文件损坏
      for (const { type, path } of (await relations(zip, sheet.path)).values()) {
        if (!/\/table$/.test(type) || !zip.file(path)) continue;
        const [table] = tags(await zip.file(path).async('string'), 'table');
        if (!table?.ref) { flag(true, '特殊结构'); continue; } // 不知道标题行在哪里
        const area = XLSX.utils.decode_range(table.ref);
        if (table.headerRowCount !== '0') sheet.locked.push({ s: area.s, e: { r: area.s.r, c: area.e.c } });
      }
    }
    return Object.assign(book, { base: bytes, format: 'xlsx' });
  }

  async function relations(zip, part) {
    const at = part.lastIndexOf('/') + 1;
    const file = zip.file(`${part.slice(0, at)}_rels/${part.slice(at)}.rels`);
    const found = new Map();
    if (!file) return found;
    for (const { Id, Type, Target } of tags(await file.async('string'), 'Relationship')) {
      const path = [];
      for (const step of (Target.startsWith('/') ? Target : part.slice(0, at) + Target).split('/')) step === '..' ? path.pop() : step && step !== '.' && path.push(step);
      found.set(Id, { type: Type, path: path.join('/') });
    }
    return found;
  }

  /** SheetJS 不保留单元格的样式编号，从原文里补上。写法不标准（省略了坐标）时返回 false */
  function tagStyles(xml, data, formats) {
    for (const [tag] of xml.matchAll(/<(?:\w+:)?c(?=[\s/>])[^>]*>/g)) {
      const ref = /\sr="([A-Z]+)(\d+)"/.exec(tag);
      if (!ref) return false;
      const cell = data[ref[2] - 1]?.[XLSX.utils.decode_col(ref[1])];
      const style = /\ss="(\d+)"/.exec(tag);
      if (!cell || !style) continue;
      cell.xf = +style[1];
      // 系统的短日期格式随语言变化，按中文习惯显示
      const id = formats[cell.xf]?.numFmtId;
      if (id === 14) cell.z = 'yyyy/m/d'; else if (id === 22) cell.z = 'yyyy/m/d h:mm';
    }
    return !/<(?:\w+:)?row(?=[\s>])(?![^>]*\sr=)[^>]*>/.test(xml);
  }

  const hex = (color) => color?.rgb && !(color.rgb === '000000' && !color.fill) ? '#' + color.rgb.slice(-6) : undefined;

  function xlsxStyles(wb, xml) {
    const { Fonts = [], Fills = [], CellXf = [] } = wb.Styles ?? {};
    const scheme = (wb.Themes?.themeElements?.clrScheme ?? []).map((c) => c.rgb);
    const borders = Array.from((/<(?:\w+:)?borders[\s>][\s\S]*?<\/(?:\w+:)?borders>/.exec(xml)?.[0] ?? '').matchAll(/<(?:\w+:)?border(?=[\s>])[^>]*>([\s\S]*?)<\/(?:\w+:)?border>|<(?:\w+:)?border\s*\/>/g), ([, body = '']) => {
      const sides = {};
      for (const side of ['top', 'right', 'bottom', 'left']) {
        const found = new RegExp(`<(?:\\w+:)?${side}\\s([^>]*[^/])>([\\s\\S]*?)</(?:\\w+:)?${side}>|<(?:\\w+:)?${side}\\s([^>]*)/>`).exec(body);
        const style = found && attributes(found[1] ?? found[3]).style;
        const [color] = tags(found?.[2] ?? '', 'color');
        if (style && style !== 'none') sides[side] = { style, color: hex({ rgb: color?.rgb ?? scheme[color?.theme] }) };
      }
      return sides;
    });
    return CellXf.map((xf) => {
      const font = Fonts[xf.fontId] ?? {}, fill = Fills[xf.fillId] ?? {}, align = xf.alignment ?? {};
      return {
        bold: !!font.bold, italic: !!font.italic, underline: !!font.underline, strike: !!font.strike, size: font.sz, font: font.name, color: hex(font.color),
        fill: fill.patternType && fill.patternType !== 'none' && fill.patternType !== 'gray125' ? hex({ ...fill.fgColor, fill: true }) : undefined,
        align: align.horizontal, valign: align.vertical, wrap: !!align.wrapText, border: borders[xf.borderId] ?? {},
      };
    });
  }

  // ---- 单元格内容 ----

  const display = (cell) => {
    if (!cell || cell.t === 'z' && !cell.f) return '';
    if (cell.w === undefined) {
      try { cell.w = cell.v === undefined && cell.f ? '=' + cell.f : cell.t === 's' ? String(cell.v) : String(XLSX.utils.format_cell(cell)); } catch { cell.w = String(cell.v ?? ''); }
    }
    return cell.w;
  };
  const isDate = (cell) => cell?.t === 'n' && !!cell.z && XLSX.SSF.is_date(cell.z);
  /** 进入编辑时显示的内容：数字用原始值，日期用能再读回来的写法 */
  function editable(cell, date1904) {
    if (!cell || cell.t === 'z') return '';
    if (cell.t === 'b') return cell.v ? 'TRUE' : 'FALSE';
    if (cell.t !== 'n') return cell.t === 'e' ? display(cell) : String(cell.v ?? '');
    if (!isDate(cell)) return /%/.test(cell.z ?? '') ? `${+(cell.v * 100).toPrecision(15)}%` : String(cell.v);
    const { y, m, d, H, M, S } = XLSX.SSF.parse_date_code(cell.v, { date1904 });
    const two = (n) => String(n).padStart(2, '0');
    const time = H || M || S || cell.v < 1 ? `${two(H)}:${two(M)}${S ? ':' + two(S) : ''}` : '';
    return cell.v < 1 ? time : [`${y}/${m}/${d}`, time].filter(Boolean).join(' ');
  }

  /** 按原单元格的格式理解输入。认不出时按文字保存，不改变用户输入的样子 */
  function parse(text, old, date1904) {
    const keep = { ...(old?.xf !== undefined && { xf: old.xf }), ...(old?.z && { z: old.z }) };
    const value = text.trim();
    if (text === '') return { t: 'z', ...keep };
    if (old?.z === '@') return { t: 's', v: text, ...keep };
    if (/^(true|false)$/i.test(value)) return { t: 'b', v: /^t/i.test(value), ...keep };
    if (keep.z && XLSX.SSF.is_date(keep.z)) {
      const found = /^(?:(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})日?)?\s*(?:(\d{1,2}):(\d{2})(?::(\d{2}))?)?$/.exec(value);
      if (found && value) {
        const [, y, m, d, H = 0, M = 0, S = 0] = found;
        const days = y ? Date.UTC(y, m - 1, d) / 864e5 + 25569 - (date1904 ? 1462 : 0) : 0;
        if (!y || new Date(Date.UTC(y, m - 1, d)).getUTCDate() === +d) return { t: 'n', v: days + (H * 3600 + M * 60 + +S) / 86400, ...keep };
      }
      return { t: 's', v: text, ...keep };
    }
    const percent = /%/.test(keep.z ?? '') && value.endsWith('%');
    const number = (percent ? value.slice(0, -1) : value).replace(/^([-+]?)[¥￥$]/, '$1');
    // 0 开头或超过 15 位的是编号、手机号、身份证号，变成数字会丢位数
    if (/^[-+]?(\d{1,3}(,\d{3})+|\d+)?(\.\d+)?(e[-+]?\d+)?$/i.test(number) && /\d/.test(number) && !/^[-+]?0\d/.test(number) && number.replace(/\D/g, '').length <= 15) {
      const v = Number(number.replace(/,/g, ''));
      if (Number.isFinite(v)) return { t: 'n', v: percent ? +(v / 100).toPrecision(15) : v, ...keep };
    }
    return { t: 's', v: text, ...keep };
  }

  // ---- 写回 ----

  async function save(book) {
    const changed = book.sheets.filter((sheet) => sheet.edits.size);
    if (!changed.length) return book.base;
    if (book.format === 'xls') return saveXLS(book, changed);
    const zip = await JSZip.loadAsync(book.base);
    for (const sheet of changed) zip.file(sheet.path, patchSheet(await zip.file(sheet.path).async('string'), sheet.edits), { date: zip.file(sheet.path).date });
    return zip.generateAsync({ type: 'uint8array', compression: 'DEFLATE' });
  }

  // 控制字符在 XML 里不合法，Excel 用 _xHHHH_ 表示；正文里恰好有这种写法时也要转义
  const xmlText = (s) => s.replace(/_(?=x[\da-f]{4}_)/gi, '_x005F_').replace(/[\0-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]/g, (c) => `_x${c.charCodeAt(0).toString(16).toUpperCase().padStart(4, '0')}_`)
    .replace(/\r\n?/g, '\n').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

  /** edits：行 → (列 → 单元格) */
  function patchSheet(xml, edits) {
    const p = /<(\w+:)?worksheet[\s>]/.exec(xml)?.[1] ?? '';
    const cellXML = (r, c, cell, old = '') => {
      if (cell.gone) return ''; // 撤销到原来没有这一格的时候
      const style = cell.xf ?? attributes(old).s;
      const head = `<${p}c r="${colName(c)}${r + 1}"${style === undefined ? '' : ` s="${style}"`}`;
      if (cell.t === 'z') return style === undefined ? '' : head + '/>';
      if (cell.t === 'e') return `${head} t="e"><${p}v>${xmlText(display(cell))}</${p}v></${p}c>`; // 撤销回原来的 #N/A 等错误值
      if (cell.t === 's') return `${head} t="inlineStr"><${p}is><${p}t xml:space="preserve">${xmlText(cell.v)}</${p}t></${p}is></${p}c>`;
      return `${head}${cell.t === 'b' ? ' t="b"' : ''}><${p}v>${cell.t === 'b' ? +cell.v : cell.v}</${p}v></${p}c>`;
    };
    const sorted = (map) => [...map].sort((a, b) => a[0] - b[0]);
    const cells = (r, body, row) => {
      const pending = sorted(row);
      let out = '', from = 0;
      const flush = (limit) => { while (pending.length && pending[0][0] < limit) out += cellXML(r, ...pending.shift()); };
      for (const m of body.matchAll(new RegExp(`<${p}c(?=[\\s/>])([^>]*?)(?:/>|>[\\s\\S]*?</${p}c>)`, 'g'))) {
        const c = XLSX.utils.decode_cell(attributes(m[1]).r).c;
        out += body.slice(from, m.index);
        flush(c);
        out += pending[0]?.[0] === c ? cellXML(r, ...pending.shift(), m[1]) : m[0];
        from = m.index + m[0].length;
      }
      flush(Infinity);
      return out + body.slice(from);
    };

    const open = new RegExp(`<${p}sheetData(\\s[^>]*?)?(/)?>`).exec(xml);
    const start = open.index + open[0].length;
    const end = open[2] ? start : xml.indexOf(`</${p}sheetData>`, start);
    const body = xml.slice(start, end), pending = sorted(edits);
    let out = '', from = 0;
    const flush = (limit) => {
      while (pending.length && pending[0][0] < limit) {
        const [r, row] = pending.shift(), content = cells(r, '', row);
        if (content) out += `<${p}row r="${r + 1}">${content}</${p}row>`;
      }
    };
    for (const m of body.matchAll(new RegExp(`<${p}row(?=[\\s/>])([^>]*?)(?:(/)>|>([\\s\\S]*?)</${p}row>)`, 'g'))) {
      const r = attributes(m[1]).r - 1;
      if (!pending.length) break;
      if (r < pending[0][0]) continue;
      out += body.slice(from, m.index);
      flush(r);
      // spans 只是提示范围，新单元格可能超出，去掉由 Excel 重新计算
      out += pending[0]?.[0] === r ? `<${p}row${m[1].replace(/\sspans="[^"]*"/, '')}>${cells(r, m[3] ?? '', pending.shift()[1])}</${p}row>` : m[0];
      from = m.index + m[0].length;
    }
    // 其余新行接在最后一行后面
    const last = body.length - (/\s*$/.exec(body)[0].length);
    if (pending.length) { out += body.slice(from, Math.max(from, last)); from = Math.max(from, last); flush(Infinity); }
    out += body.slice(from);

    const area = tags(xml, 'dimension')[0]?.ref;
    const head = xml.slice(0, open.index).replace(new RegExp(`(<${p}dimension\\s[^>]*ref=")[^"]*"`), (_, before) => {
      const box = XLSX.utils.decode_range(area);
      for (const [r, row] of edits) for (const [c, cell] of row) if (cell.t !== 'z') {
        box.s.r = Math.min(box.s.r, r); box.e.r = Math.max(box.e.r, r); box.s.c = Math.min(box.s.c, c); box.e.c = Math.max(box.e.c, c);
      }
      return `${before}${XLSX.utils.encode_range(box)}"`;
    });
    return `${head}<${p}sheetData${open[1] ?? ''}>${out}</${p}sheetData>${xml.slice(open[2] ? start : end + `</${p}sheetData>`.length)}`;
  }

  // ---- 旧版 .xls（BIFF8）----

  const BOF = 0x809, EOF = 0x0a, SHEET = 0x85, SST = 0xfc, CONTINUE = 0x3c, DIMENSIONS = 0x200, ROW = 0x208;
  // 记录类型 → 每格从哪里读行、列和样式
  const CELLS = new Set([0x203, 0x27e, 0xbd, 0xfd, 0x204, 0xd6, 0x201, 0xbe, 0x205]);
  // 记录了绝对位置的索引，改动后会失效；都是可选的，Excel 打开时会重建
  const INDEXES = new Set([0x20b, 0xd7, 0xff]);

  function* records(stream) {
    const view = new DataView(stream.buffer, stream.byteOffset, stream.byteLength);
    for (let at = 0; at + 4 <= stream.length;) {
      const type = view.getUint16(at, true), length = view.getUint16(at + 2, true);
      if (!type && !length) return;
      yield { type, at, data: stream.subarray(at + 4, at + 4 + length), view: new DataView(stream.buffer, stream.byteOffset + at + 4, Math.min(length, stream.length - at - 4)) };
      at += 4 + length;
    }
  }
  const bytesOf = (content) => Uint8Array.from(content);

  function openXLS(bytes) {
    const cfb = XLSX.CFB.read(bytes, { type: 'array' });
    const names = cfb.FullPaths.map((path) => path.toLowerCase());
    if (names.some((name) => name.endsWith('/encryptedpackage'))) throw new Error('password');
    const entry = XLSX.CFB.find(cfb, '/Workbook');
    const book = assemble(read(bytes), []);
    if (!entry) return note(book, 'Excel 95 及更早的格式不能直接修改');

    const flag = (found, reason) => { if (found && !book.reasons.includes(reason)) book.reasons.push(reason); };
    flag(names.some((name) => /_vba_project/.test(name)), '宏');
    flag(names.some((name) => /_sx_db_cur/.test(name)), '数据透视表');
    flag(names.some((name) => /_signatures$|_xmlsignatures/.test(name)), '数字签名');
    const fonts = [], formats = [], starts = new Map();
    let palette = PALETTE, sheet = null;
    for (const { type, at, data, view } of records(bytesOf(entry.content))) {
      const u16 = (offset) => view.getUint16(offset, true);
      if (type === BOF) {
        sheet = starts.get(at) ?? sheet;
        flag(u16(2) === 0x20, '图表');
        flag(u16(2) === 0x40, '宏');
      } else if (type === SHEET) {
        const wide = data[7] & 1, chars = data.subarray(8, 8 + data[6] * (wide + 1));
        const name = wide ? new TextDecoder('utf-16le').decode(chars) : String.fromCharCode(...chars);
        starts.set(view.getUint32(0, true), book.sheets.find((s) => s.name === name) ?? {});
      } else if (type === 0x31) {
        fonts.push({ size: u16(0) / 20, italic: !!(data[2] & 2), strike: !!(data[2] & 8), color: u16(4), bold: u16(6) >= 600, underline: data[10] > 0 });
        if (fonts.length === 4) fonts.push({}); // 编号 4 从不使用
      } else if (type === 0xe0) {
        formats.push(view);
      } else if (type === 0x92) {
        palette = Array.from({ length: u16(0) }, (_, i) => Array.from(data.subarray(2 + i * 4, 5 + i * 4), (b) => b.toString(16).padStart(2, '0')).join(''));
      } else if (CELLS.has(type) && sheet?.data) {
        const r = u16(0), first = u16(2), step = { 0xbd: 6, 0xbe: 2 }[type], count = step ? Math.floor((data.length - 6) / step) : 1;
        for (let i = 0; i < count; i++) {
          const cell = sheet.data[r]?.[first + i];
          if (cell) { cell.xf = u16(4 + i * (step ?? 0)); if (cell.z === 'm/d/yy') cell.z = 'yyyy/m/d'; }
        }
      } else if (type === 0x41 && sheet) {
        sheet.freeze = [u16(2), u16(0)];
      } else if (type === 0x23e && sheet) {
        sheet.frozen = !!(u16(0) & 8);
      } else {
        flag([0x06, 0x21, 0x221, 0x4bc].includes(type), '公式');
        flag(type === 0x1b0 || type === 0x879, '条件格式');
        flag(type === 0xb0, '数据透视表');
        flag(type === 0x12 && u16(0) !== 0, '工作表保护');
      }
    }
    for (const sheet of book.sheets) if (!sheet.frozen) sheet.freeze = [0, 0];
    const color = (index) => index === 8 || index >= 64 ? undefined : '#' + (index < 8 ? PALETTE[index] : palette[index - 8] ?? '000000');
    const line = ['', 'thin', 'medium', 'dashed', 'dotted', 'thick', 'double', 'hair', 'mediumDashed', 'dashDot', 'mediumDashDot', 'dashDotDot', 'mediumDashDotDot', 'slantDashDot'];
    book.styles = formats.map((view) => {
      const { color: ink, ...font } = fonts[view.getUint16(0, true)] ?? {};
      const align = view.getUint8(6), sides = view.getUint32(10, true), more = view.getUint32(14, true), fill = view.getUint16(18, true);
      const border = {};
      [['left', sides, sides >>> 16], ['right', sides >>> 4, sides >>> 23], ['top', sides >>> 8, more], ['bottom', sides >>> 12, more >>> 7]].forEach(([side, style, ink]) => { if (style & 15) border[side] = { style: line[style & 15], color: color(ink & 127) }; });
      return {
        ...font, color: ink === undefined ? undefined : color(ink), fill: more >>> 26 ? color(fill & 127) ?? (more >>> 26 === 1 && (fill & 127) === 8 ? '#000000' : undefined) : undefined,
        align: [undefined, 'left', 'center', 'right', 'fill', 'justify', 'centerContinuous', 'distributed'][align & 7], valign: ['top', 'center', 'bottom'][align >> 4 & 7], wrap: !!(align & 8), border,
      };
    });
    return Object.assign(book, { base: bytes, format: 'xls' });
  }

  const PALETTE = '000000 ffffff ff0000 00ff00 0000ff ffff00 ff00ff 00ffff 800000 008000 000080 808000 800080 008080 c0c0c0 808080 9999ff 993366 ffffcc ccffff 660066 ff8080 0066cc ccccff 000080 ff00ff ffff00 00ffff 800080 800000 008080 0000ff 00ccff ccffff ccffcc ffff99 99ccff ff99cc cc99ff ffcc99 3366ff 33cccc 99cc00 ffcc00 ff9900 ff6600 666699 969696 003366 339966 003300 333300 993300 993366 333399 333333'.split(' ');

  function saveXLS(book, changed) {
    const cfb = XLSX.CFB.read(book.base, { type: 'array' });
    const entry = XLSX.CFB.find(cfb, '/Workbook');
    const stream = bytesOf(entry.content), all = [...records(stream)];
    const out = [], moved = new Map();
    let size = 0;
    const emit = (type, data) => {
      const record = new Uint8Array(4 + data.length), view = new DataView(record.buffer);
      view.setUint16(0, type, true); view.setUint16(2, data.length, true); record.set(data, 4);
      out.push(record); size += record.length;
      return record;
    };

    // 新文字接在共享字符串表后面
    const texts = changed.flatMap((sheet) => [...sheet.edits.values()].flatMap((row) => [...row.values()].filter((cell) => cell.t === 's')));
    const table = all.find((record) => record.type === SST);
    const known = table ? table.view.getUint32(4, true) : 0;
    const index = new Map(texts.map((cell, i) => [cell, known + i]));
    const strings = () => {
      for (const { v } of texts) {
        const limit = 4000, head = new Uint8Array(3 + 2 * Math.min(v.length, limit)), units = (part, target, at) => { for (let i = 0; i < part.length; i++) new DataView(target.buffer).setUint16(at + i * 2, part.charCodeAt(i), true); };
        new DataView(head.buffer).setUint16(0, v.length, true); head[2] = 1;
        units(v.slice(0, limit), head, 3); emit(CONTINUE, head);
        for (let at = limit; at < v.length; at += limit) { const part = v.slice(at, at + limit), more = new Uint8Array(1 + part.length * 2); more[0] = 1; units(part, more, 1); emit(CONTINUE, more); }
      }
    };
    const counts = (data) => { const next = Uint8Array.from(data), view = new DataView(next.buffer); view.setUint32(0, view.getUint32(0, true) + texts.length, true); view.setUint32(4, known + texts.length, true); return next; };

    const boundaries = [], starts = new Map();
    let pending = [], inCells = false, afterCell = false, globals = true, inTable = false;
    const cellRecord = (r, c, cell) => {
      if (cell.gone) return;
      const data = new Uint8Array(cell.t === 'n' ? 14 : cell.t === 's' ? 10 : cell.t === 'b' || cell.t === 'e' ? 8 : 6), view = new DataView(data.buffer);
      view.setUint16(0, r, true); view.setUint16(2, c, true); view.setUint16(4, cell.xf ?? 15, true);
      if (cell.t === 'n') view.setFloat64(6, cell.v, true); else if (cell.t === 's') view.setUint32(6, index.get(cell), true); else if (cell.t === 'b') data[6] = +cell.v; else if (cell.t === 'e') { data[6] = cell.v; data[7] = 1; }
      emit({ n: 0x203, s: 0xfd, b: 0x205, e: 0x205, z: 0x201 }[cell.t], data);
    };
    const flush = (r, c) => { while (pending.length && (pending[0][0] < r || pending[0][0] === r && pending[0][1] < c)) cellRecord(...pending.shift()); };
    for (const { type, at, data, view } of all) {
      if (INDEXES.has(type)) continue;
      if (globals && inTable && type !== CONTINUE) { strings(); inTable = false; }
      if (type === BOF) moved.set(at, size);
      if (type === SHEET) { starts.set(view.getUint32(0, true), data); boundaries.push([emit(type, data), view.getUint32(0, true)]); continue; }
      if (type === SST) { emit(type, counts(data)); inTable = true; continue; }
      if (type === EOF && globals) {
        if (!table && texts.length) { emit(SST, counts(new Uint8Array(8))); strings(); }
        globals = false;
      }
      if (type === BOF && starts.has(at)) {
        const name = starts.get(at), wide = name[7] & 1, chars = name.subarray(8, 8 + name[6] * (wide + 1));
        const title = wide ? new TextDecoder('utf-16le').decode(chars) : String.fromCharCode(...chars);
        const sheet = changed.find((s) => s.name === title);
        pending = sheet ? [...sheet.edits].flatMap(([r, row]) => [...row].map(([c, cell]) => [r, c, cell])).sort((a, b) => a[0] - b[0] || a[1] - b[1]) : [];
      }
      if (type === DIMENSIONS && pending.length) {
        const next = Uint8Array.from(data), box = new DataView(next.buffer);
        for (const [r, c, cell] of pending) if (cell.t !== 'z') {
          const empty = box.getUint32(4, true) === 0;
          box.setUint32(0, empty ? r : Math.min(box.getUint32(0, true), r), true); box.setUint32(4, Math.max(box.getUint32(4, true), r + 1), true);
          box.setUint16(8, empty ? c : Math.min(box.getUint16(8, true), c), true); box.setUint16(10, Math.max(box.getUint16(10, true), c + 1), true);
        }
        emit(type, next); inCells = true; afterCell = false;
        continue;
      }
      if (inCells && type === ROW) {
        // 每 32 行一组：先是行记录，后是单元格。进入下一组前写完前面的行
        const r = view.getUint16(0, true);
        if (afterCell) flush(r, 0);
        afterCell = false;
        const right = Math.max(view.getUint16(4, true), ...pending.filter((edit) => edit[0] === r).map((edit) => edit[1] + 1));
        const next = Uint8Array.from(data); new DataView(next.buffer).setUint16(4, right, true); emit(type, next);
        continue;
      }
      if (inCells && CELLS.has(type)) {
        afterCell = true;
        const r = view.getUint16(0, true), first = view.getUint16(2, true), step = { 0xbd: 6, 0xbe: 2 }[type], count = step ? Math.floor((data.length - 6) / step) : 1;
        flush(r, first);
        const hit = (c) => pending[0]?.[0] === r && pending[0][1] === c;
        if (!step) { if (hit(first)) cellRecord(...pending.shift()); else emit(type, data); continue; }
        if (!(pending[0]?.[0] === r && pending[0][1] < first + count)) { emit(type, data); continue; }
        // 一条记录里连着多格，拆成单格再替换其中一格
        for (let i = 0; i < count; i++) {
          if (hit(first + i)) { cellRecord(...pending.shift()); continue; }
          const single = new Uint8Array(4 + step); new DataView(single.buffer).setUint16(0, r, true); new DataView(single.buffer).setUint16(2, first + i, true);
          single.set(data.subarray(4 + i * step, 4 + (i + 1) * step), 4); emit(step === 6 ? 0x27e : 0x201, single);
        }
        continue;
      }
      if (inCells) { flush(Infinity, 0); inCells = false; }
      emit(type, data);
    }
    for (const [record, at] of boundaries) new DataView(record.buffer).setUint32(4, moved.get(at), true);
    const result = new Uint8Array(size);
    let at = 0;
    for (const record of out) { result.set(record, at); at += record.length; }
    entry.content = result; entry.size = result.length;
    return Uint8Array.from(XLSX.CFB.write(cfb, { type: 'array' }));
  }

  return { open, save, parse, display, editable, patchSheet };
})();
