import Foundation
import ImageIO
import UniformTypeIdentifiers

/// markpeak.js 中 wordModel() 给出的内容模型
struct WordRun: Decodable {
    var text: String?
    var b, i, s, u, code, mark, sup, sub, br, tab, muted: Int?
    var href, anchor, color: String?
    var shot: Int?
    var width, height, depth: Double?
    var alt, src: String?
}

struct WordList: Decodable {
    var id: Int
    var ordered: Bool
    var level: Int
    var start: Int
    /// 任务列表自带勾选框，不再加项目符号
    var plain: Bool
    /// 同一列表项的后续段落，只缩进不编号
    var continued: Bool?
}

struct WordCell: Decodable {
    var runs: [WordRun]
    var header: Bool
    var align: String?
    var span: Int?
}

struct WordBlock: Decodable {
    var kind: String
    var runs: [WordRun]?
    var heading: Int?
    var id: String?
    var align: String?
    var quote: Int?
    var callout: String?
    var title: Int?
    /// 简历页头：姓名和联系方式
    var head: Int?
    var list: WordList?
    var lines: [[WordRun]]?
    var rows: [[WordCell]]?
    var widths: [Double]?

    var allRuns: [WordRun] { (runs ?? []) + (rows ?? []).flatMap { $0.flatMap(\.runs) } }
}

/// 直接写出 docx：标题、列表和表格都是 Word 自带的样式，可以继续编辑。
struct DocxWriter {
    private let title: String
    private let resume: ResumeState?
    private var photo: Int?
    private var media: [(name: String, data: Data)] = []
    private var mediaByShot: [Int: Int] = [:]
    private var mediaByKey: [String: Int] = [:]
    private var links: [String] = []
    private var bookmarks: [String: Int] = [:]
    private var drawings = 0
    private var bookmarkSerial = 0

    /// 左右边距：普通文稿 1 英寸，简历 16 毫米
    private var margin: Int { resume == nil ? 1440 : 907 }
    private var contentTwips: Int { 11906 - margin * 2 }
    private var contentEMU: Double { Double(contentTwips) * 635 }
    private var accent: String { String((resume?.color ?? "#1F4E8C").dropFirst()) }

    init(title: String, resume: ResumeState? = nil, photo: Data? = nil) {
        self.title = title
        self.resume = resume
        if let photo {
            media.append(("photo.jpeg", photo))
            self.photo = 0
        }
    }

    /// 证件照按 5:7 居中裁切，缩到打印够用的大小
    static func portrait(_ url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                         kCGImageSourceThumbnailMaxPixelSize: 1400] as CFDictionary) else { return nil }
        let width = min(CGFloat(image.width), CGFloat(image.height) * 5 / 7), height = width * 7 / 5
        guard let cropped = image.cropping(to: CGRect(x: (CGFloat(image.width) - width) / 2, y: (CGFloat(image.height) - height) / 2, width: width, height: height)) else { return nil }
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, cropped, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    mutating func add(_ data: Data, ext: String, for shot: Int, key: String?) {
        if let key, let index = mediaByKey[key] { mediaByShot[shot] = index; return }
        media.append(("image\(media.count + 1).\(ext)", data))
        mediaByShot[shot] = media.count - 1
        if let key { mediaByKey[key] = media.count - 1 }
    }

    /// Word 能直接显示的位图用原文件，按内容判断格式
    static func original(_ url: URL) -> (data: Data, ext: String)? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 20 * 1024 * 1024,
              let data = try? Data(contentsOf: url), let image = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(image).flatMap({ UTType($0 as String) }) else { return nil }
        // 带旋转信息的照片在 Word 里会躺倒，改用截图
        let orientation = (CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? Int ?? 1
        guard orientation == 1 else { return nil }
        switch type {
        case .png: return (data, "png")
        case .jpeg: return (data, "jpeg")
        case .gif: return (data, "gif")
        default: return nil
        }
    }

    mutating func finish(_ blocks: [WordBlock]) throws -> Data {
        for block in blocks { if let id = block.id, !id.isEmpty, bookmarks[id] == nil { bookmarks[id] = bookmarks.count + 1 } }
        var body = ""
        let head = photo == nil ? 0 : blocks.prefix { $0.head == 1 }.count
        if photo != nil { body += header(Array(blocks.prefix(head))) }
        for block in blocks.dropFirst(head) { body += xml(for: block) }
        let document = Self.head + "<w:document \(Self.namespaces)><w:body>\(body)<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/>"
            + "<w:pgMar w:top=\"\(resume == nil ? 1440 : 740)\" w:right=\"\(margin)\" w:bottom=\"\(resume == nil ? 1440 : 680)\" w:left=\"\(margin)\" w:header=\"\(resume == nil ? 720 : 400)\" w:footer=\"\(resume == nil ? 720 : 400)\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>"

        var relations = "<Relationship Id=\"rIdStyles\" Type=\"\(Self.relation)/styles\" Target=\"styles.xml\"/>"
            + "<Relationship Id=\"rIdNumbering\" Type=\"\(Self.relation)/numbering\" Target=\"numbering.xml\"/>"
        for (index, item) in media.enumerated() {
            relations += "<Relationship Id=\"rIdImage\(index)\" Type=\"\(Self.relation)/image\" Target=\"media/\(item.name)\"/>"
        }
        for (index, link) in links.enumerated() {
            relations += "<Relationship Id=\"rIdLink\(index)\" Type=\"\(Self.relation)/hyperlink\" Target=\"\(Self.escape(link))\" TargetMode=\"External\"/>"
        }
        let package = "http://schemas.openxmlformats.org/package/2006"
        let word = "application/vnd.openxmlformats-officedocument.wordprocessingml"
        var zip = ZipWriter()
        zip.add("[Content_Types].xml", Self.head + "<Types xmlns=\"\(package)/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
            + "<Default Extension=\"xml\" ContentType=\"application/xml\"/><Default Extension=\"png\" ContentType=\"image/png\"/>"
            + "<Default Extension=\"jpeg\" ContentType=\"image/jpeg\"/><Default Extension=\"gif\" ContentType=\"image/gif\"/>"
            + "<Override PartName=\"/word/document.xml\" ContentType=\"\(word).document.main+xml\"/><Override PartName=\"/word/styles.xml\" ContentType=\"\(word).styles+xml\"/>"
            + "<Override PartName=\"/word/numbering.xml\" ContentType=\"\(word).numbering+xml\"/>"
            + "<Override PartName=\"/docProps/core.xml\" ContentType=\"application/vnd.openxmlformats-package.core-properties+xml\"/></Types>")
        zip.add("_rels/.rels", Self.head + "<Relationships xmlns=\"\(package)/relationships\"><Relationship Id=\"rId1\" Type=\"\(Self.relation)/officeDocument\" Target=\"word/document.xml\"/>"
            + "<Relationship Id=\"rId2\" Type=\"\(package)/relationships/metadata/core-properties\" Target=\"docProps/core.xml\"/></Relationships>")
        zip.add("docProps/core.xml", Self.head + "<cp:coreProperties xmlns:cp=\"\(package)/metadata/core-properties\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\">"
            + "<dc:title>\(Self.escape(title))</dc:title></cp:coreProperties>")
        zip.add("word/document.xml", document)
        zip.add("word/_rels/document.xml.rels", Self.head + "<Relationships xmlns=\"\(package)/relationships\">\(relations)</Relationships>")
        zip.add("word/styles.xml", styles)
        zip.add("word/numbering.xml", numbering(blocks.compactMap(\.list)))
        for item in media { zip.add("word/media/\(item.name)", item.data, compress: false) }
        return zip.finish()
    }

    // MARK: 段落

    private static let calloutColors = ["note": ("2A6FC9", "EEF4FC"), "tip": ("15803D", "EDF8F0"), "important": ("7C3AED", "F4EFFD"),
                                        "warning": ("B45309", "FDF5E7"), "caution": ("B91C1C", "FCEEEE")]

    private mutating func xml(for block: WordBlock) -> String {
        switch block.kind {
        case "rule":
            return "<w:p><w:pPr><w:pBdr><w:bottom w:val=\"single\" w:sz=\"6\" w:space=\"1\" w:color=\"D9D9D9\"/></w:pBdr></w:pPr></w:p>"
        case "code":
            var content = ""
            for (index, line) in (block.lines ?? []).enumerated() {
                if index > 0 { content += "<w:r><w:br/></w:r>" }
                for run in line {
                    let color = run.color.flatMap { $0.count == 6 ? "<w:rPr><w:color w:val=\"\($0)\"/></w:rPr>" : nil } ?? ""
                    content += "<w:r>\(color)\(Self.text(run.text ?? ""))</w:r>"
                }
            }
            return paragraph(block, style: "CodeBlock", content: content)
        case "table": return table(block)
        default:
            var content = ""
            for run in block.runs ?? [] { content += inline(run) }
            if let id = block.id, let mark = bookmarks[id] {
                bookmarkSerial += 1
                content = "<w:bookmarkStart w:id=\"\(bookmarkSerial)\" w:name=\"mp\(mark)\"/>\(content)<w:bookmarkEnd w:id=\"\(bookmarkSerial)\"/>"
            }
            let style = block.heading.map { "Heading\($0)" } ?? (block.callout == nil && block.quote != nil ? "Quote" : nil)
            return paragraph(block, style: style, content: content)
        }
    }

    /// pPr 的子元素顺序由规范固定：样式、编号、边框、底纹、缩进、对齐
    private func paragraph(_ block: WordBlock, style: String?, content: String) -> String {
        var properties = style.map { "<w:pStyle w:val=\"\($0)\"/>" } ?? ""
        let quote = block.quote ?? 0
        var left = 0
        var hanging = 0
        if let list = block.list {
            left = 420 * (min(list.level, 8) + 1)
            if list.continued != true, !list.plain {
                properties += "<w:numPr><w:ilvl w:val=\"\(min(list.level, 8))\"/><w:numId w:val=\"\(list.id)\"/></w:numPr>"
                hanging = 420
            } else if list.continued != true {
                hanging = 300
            }
        }
        if let callout = block.callout, let (color, tint) = Self.calloutColors[callout] {
            properties += "<w:pBdr><w:left w:val=\"single\" w:sz=\"24\" w:space=\"8\" w:color=\"\(color)\"/></w:pBdr><w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"\(tint)\"/>"
            left += 240 * quote
        } else if quote > 0 {
            if style != "Quote" { properties += style == "CodeBlock" ? "" : "<w:pBdr><w:left w:val=\"single\" w:sz=\"18\" w:space=\"8\" w:color=\"BCD6F0\"/></w:pBdr>" }
            left += 240 * quote
        }
        if block.runs?.contains(where: { $0.tab == 1 }) == true { properties += "<w:tabs><w:tab w:val=\"right\" w:pos=\"\(contentTwips)\"/></w:tabs>" }
        if left > 0 { properties += "<w:ind w:left=\"\(left)\"\(hanging > 0 ? " w:hanging=\"\(hanging)\"" : "")/>" }
        if let align = block.align ?? (block.head == 1 && resume?.style != .modern ? "center" : nil) { properties += "<w:jc w:val=\"\(align)\"/>" }
        var body = content
        if block.title == 1, let callout = block.callout, let color = Self.calloutColors[callout]?.0 {
            body = content.replacingOccurrences(of: "<w:r><w:t", with: "<w:r><w:rPr><w:b/><w:color w:val=\"\(color)\"/></w:rPr><w:t")
        }
        return "<w:p>\(properties.isEmpty ? "" : "<w:pPr>\(properties)</w:pPr>")\(body)</w:p>"
    }

    private mutating func inline(_ run: WordRun, bold: Bool = false) -> String {
        if run.br == 1 { return "<w:r><w:br/></w:r>" }
        if run.tab == 1 { return "<w:r><w:tab/></w:r>" }
        if let shot = run.shot {
            if let index = mediaByShot[shot] { return drawing(run, media: index) }
            return "<w:r>\(Self.text(run.alt ?? ""))</w:r>"
        }
        guard let value = run.text, !value.isEmpty else { return "" }
        var format = ""
        // rPr 的子元素顺序同样固定
        if run.code == 1 { format += "<w:rStyle w:val=\"CodeText\"/>" }
        if run.b == 1 || bold { format += "<w:b/>" } else if run.muted == 1 { format += "<w:b w:val=\"0\"/>" }
        if run.i == 1 { format += "<w:i/>" }
        if run.s == 1 { format += "<w:strike/>" }
        let link = run.href != nil || run.anchor != nil
        if link { format += "<w:color w:val=\"2463B5\"/>" } else if run.muted == 1 { format += "<w:color w:val=\"5E636E\"/><w:sz w:val=\"19\"/>" }
        if run.u == 1 || (link && run.sup != 1) { format += "<w:u w:val=\"single\"/>" }
        if run.mark == 1 { format += "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"FBE7A1\"/>" }
        if run.sup == 1 { format += "<w:vertAlign w:val=\"superscript\"/>" } else if run.sub == 1 { format += "<w:vertAlign w:val=\"subscript\"/>" }
        let result = "<w:r>\(format.isEmpty ? "" : "<w:rPr>\(format)</w:rPr>")\(Self.text(value))</w:r>"
        if let anchor = run.anchor, let mark = bookmarks[anchor] { return "<w:hyperlink w:anchor=\"mp\(mark)\">\(result)</w:hyperlink>" }
        if let href = run.href, URL(string: href) != nil {
            let index = links.firstIndex(of: href) ?? { links.append(href); return links.count - 1 }()
            return "<w:hyperlink r:id=\"rIdLink\(index)\">\(result)</w:hyperlink>"
        }
        return result
    }

    private mutating func drawing(_ run: WordRun, media index: Int) -> String {
        drawings += 1
        let width = max(1, run.width ?? 1) * 9525, height = max(1, run.height ?? 1) * 9525
        let ratio = min(1, contentEMU / width)
        let size = "cx=\"\(Int(width * ratio))\" cy=\"\(Int(height * ratio))\""
        let alt = Self.escape(run.alt ?? "")
        // 行内公式按基线下沉，单位是半磅
        let drop = Int(((run.depth ?? 0) * 1.5).rounded())
        let position = drop > 0 ? "<w:rPr><w:position w:val=\"-\(drop)\"/></w:rPr>" : ""
        let picture = "http://schemas.openxmlformats.org/drawingml/2006/picture"
        return "<w:r>\(position)<w:drawing><wp:inline distT=\"0\" distB=\"0\" distL=\"0\" distR=\"0\"><wp:extent \(size)/>"
            + "<wp:docPr id=\"\(drawings)\" name=\"图 \(drawings)\" descr=\"\(alt)\"/><a:graphic xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\"><a:graphicData uri=\"\(picture)\">"
            + "<pic:pic xmlns:pic=\"\(picture)\"><pic:nvPicPr><pic:cNvPr id=\"\(drawings)\" name=\"\(media[index].name)\" descr=\"\(alt)\"/><pic:cNvPicPr/></pic:nvPicPr>"
            + "<pic:blipFill><a:blip r:embed=\"rIdImage\(index)\"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>"
            + "<pic:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext \(size)/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom></pic:spPr></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r>"
    }

    /// 页头和证件照放进一行无边框表格：照片不会压到下面的栏目，各种软件里位置都一致
    private mutating func header(_ blocks: [WordBlock]) -> String {
        guard let photo, let resume else { return "" }
        let side = Int(resume.photoWidth * 56.7) + 200
        // 居中的页头在左侧留出同样的宽度，姓名才在页面正中
        let widths = resume.style == .modern ? [contentTwips - side, side] : [side, contentTwips - side * 2, side]
        var cells = resume.style == .modern ? [] : ["<w:p/>"]
        let text = blocks.map { xml(for: $0) }.joined()
        cells.append(text.isEmpty ? "<w:p/>" : text)
        let pixels = resume.photoWidth * 96 / 25.4
        cells.append("<w:p><w:pPr><w:spacing w:after=\"0\"/><w:jc w:val=\"right\"/></w:pPr>" + drawing(WordRun(width: pixels, height: pixels * 7 / 5, alt: "证件照"), media: photo) + "</w:p>")
        return "<w:tbl><w:tblPr><w:tblW w:w=\"\(contentTwips)\" w:type=\"dxa\"/><w:tblLayout w:type=\"fixed\"/><w:tblCellMar><w:left w:w=\"0\" w:type=\"dxa\"/><w:right w:w=\"0\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr><w:tblGrid>"
            + widths.map { "<w:gridCol w:w=\"\($0)\"/>" }.joined() + "</w:tblGrid><w:tr>"
            + zip(widths, cells).map { "<w:tc><w:tcPr><w:tcW w:w=\"\($0)\" w:type=\"dxa\"/></w:tcPr>\($1)</w:tc>" }.joined() + "</w:tr></w:tbl>"
    }

    private mutating func table(_ block: WordBlock) -> String {
        let rows = block.rows ?? []
        let columns = max(1, rows.map { $0.reduce(0) { $0 + max(1, $1.span ?? 1) } }.max() ?? 1)
        var widths = (block.widths ?? []).map { max(1, $0) }
        if widths.count != columns { widths = Array(repeating: 1, count: columns) }
        // 窄表格保持原宽，宽表格压到页面宽度以内
        let total = widths.reduce(0, +)
        let target = block.widths?.count == columns ? min(Double(contentTwips), total * 15) : Double(contentTwips)
        let twips = widths.map { Int($0 / total * target) }
        var xml = "<w:tbl><w:tblPr><w:tblW w:w=\"\(twips.reduce(0, +))\" w:type=\"dxa\"/><w:tblBorders>"
        for side in ["top", "left", "bottom", "right", "insideH", "insideV"] { xml += "<w:\(side) w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"D9D9D9\"/>" }
        xml += "</w:tblBorders><w:tblCellMar><w:top w:w=\"60\" w:type=\"dxa\"/><w:left w:w=\"110\" w:type=\"dxa\"/><w:bottom w:w=\"60\" w:type=\"dxa\"/><w:right w:w=\"110\" w:type=\"dxa\"/></w:tblCellMar></w:tblPr><w:tblGrid>"
        xml += twips.map { "<w:gridCol w:w=\"\($0)\"/>" }.joined() + "</w:tblGrid>"
        for row in rows where !row.isEmpty {
            xml += "<w:tr>" + (row.allSatisfy(\.header) ? "<w:trPr><w:tblHeader/></w:trPr>" : "")
            var column = 0
            for cell in row {
                let span = min(max(1, cell.span ?? 1), max(1, columns - column))
                let width = twips[min(column, columns - 1)..<min(columns, column + span)].reduce(0, +)
                column += span
                xml += "<w:tc><w:tcPr><w:tcW w:w=\"\(width)\" w:type=\"dxa\"/>" + (span > 1 ? "<w:gridSpan w:val=\"\(span)\"/>" : "")
                    + (cell.header ? "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F3F4F6\"/>" : "") + "</w:tcPr><w:p><w:pPr><w:spacing w:after=\"0\"/>"
                    + (cell.align.map { "<w:jc w:val=\"\($0)\"/>" } ?? "") + "</w:pPr>"
                for run in cell.runs { xml += inline(run, bold: cell.header) }
                xml += "</w:p></w:tc>"
            }
            for index in column..<max(column, columns) { xml += "<w:tc><w:tcPr><w:tcW w:w=\"\(twips[index])\" w:type=\"dxa\"/></w:tcPr><w:p/></w:tc>" }
            xml += "</w:tr>"
        }
        // 表格后必须有段落，否则相邻的两个表格会并在一起
        return xml + "</w:tbl><w:p><w:pPr><w:spacing w:after=\"60\" w:line=\"240\" w:lineRule=\"auto\"/></w:pPr></w:p>"
    }

    // MARK: 样式与编号

    private func numbering(_ lists: [WordList]) -> String {
        let bullets = ["•", "◦", "▪"]
        func levels(_ body: (Int) -> String) -> String {
            (0..<9).map { "<w:lvl w:ilvl=\"\($0)\"><w:start w:val=\"1\"/>\(body($0))<w:lvlJc w:val=\"left\"/><w:pPr><w:ind w:left=\"\(420 * ($0 + 1))\" w:hanging=\"420\"/></w:pPr></w:lvl>" }.joined()
        }
        var xml = Self.head + "<w:numbering \(Self.namespaces)>"
        xml += "<w:abstractNum w:abstractNumId=\"1\"><w:multiLevelType w:val=\"hybridMultilevel\"/>" + levels { "<w:numFmt w:val=\"bullet\"/><w:lvlText w:val=\"\(bullets[$0 % 3])\"/>" } + "</w:abstractNum>"
        xml += "<w:abstractNum w:abstractNumId=\"2\"><w:multiLevelType w:val=\"hybridMultilevel\"/>" + levels { "<w:numFmt w:val=\"decimal\"/><w:lvlText w:val=\"%\($0 + 1).\"/>" } + "</w:abstractNum>"
        var seen: Set<Int> = []
        for list in lists where seen.insert(list.id).inserted {
            xml += "<w:num w:numId=\"\(list.id)\"><w:abstractNumId w:val=\"\(list.ordered ? 2 : 1)\"/>"
            // 每个有序列表单独从自己的起始值编号
            if list.ordered { xml += "<w:lvlOverride w:ilvl=\"\(min(list.level, 8))\"><w:startOverride w:val=\"\(max(0, list.start))\"/></w:lvlOverride>" }
            xml += "</w:num>"
        }
        return xml + "</w:numbering>"
    }

    private static let head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"
    private static let relation = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let namespaces = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"\(relation)\" "
        + "xmlns:wp=\"http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing\""

    private var styles: String {
        func paragraph(_ id: String, _ name: String, _ properties: String, _ run: String, next: String? = "Normal") -> String {
            "<w:style w:type=\"paragraph\" w:styleId=\"\(id)\"><w:name w:val=\"\(name)\"/><w:basedOn w:val=\"Normal\"/>" + (next.map { "<w:next w:val=\"\($0)\"/>" } ?? "")
                + "<w:qFormat/><w:pPr>\(properties)</w:pPr><w:rPr>\(run)</w:rPr></w:style>"
        }
        let mono = "<w:rFonts w:ascii=\"Menlo\" w:hAnsi=\"Menlo\" w:cs=\"Menlo\"/>"
        let serif = resume?.style == .serif
        let latin = serif ? "Times New Roman" : "Calibri", chinese = serif ? "SimSun" : "DengXian", size = resume == nil ? 22 : 21
        var xml = Self.head + "<w:styles \(Self.namespaces)><w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii=\"\(latin)\" w:hAnsi=\"\(latin)\" w:eastAsia=\"\(chinese)\" w:cs=\"\(latin)\"/>"
            + "<w:sz w:val=\"\(size)\"/><w:szCs w:val=\"\(size)\"/><w:lang w:val=\"en-US\" w:eastAsia=\"zh-CN\"/></w:rPr></w:rPrDefault>"
            + "<w:pPrDefault><w:pPr><w:spacing w:after=\"\(resume == nil ? 140 : 40)\" w:line=\"\(resume == nil ? 312 : 288)\" w:lineRule=\"auto\"/></w:pPr></w:pPrDefault></w:docDefaults>"
            + "<w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/><w:qFormat/></w:style>"
        for (level, size) in (resume == nil ? [40, 32, 27, 24, 22, 22] : [40, 25, 22, 22, 21, 21]).enumerated() {
            var border = ""
            var color = level > 3 ? "5F6370" : "16181E"
            var spacing = "w:before=\"\(level == 0 ? 120 : 300)\" w:after=\"120\""
            if let resume {
                spacing = ["w:before=\"0\" w:after=\"60\"", "w:before=\"200\" w:after=\"90\""].dropFirst(level).first ?? "w:before=\"100\" w:after=\"30\""
                if level == 1 {
                    if resume.style != .serif { color = accent }
                    border = resume.style == .modern ? "<w:pBdr><w:left w:val=\"single\" w:sz=\"24\" w:space=\"6\" w:color=\"\(accent)\"/></w:pBdr>"
                        : "<w:pBdr><w:bottom w:val=\"single\" w:sz=\"8\" w:space=\"2\" w:color=\"\(accent)\"/></w:pBdr>"
                }
            }
            xml += paragraph("Heading\(level + 1)", "heading \(level + 1)",
                             "<w:keepNext/><w:keepLines/>\(border)<w:spacing \(spacing)/><w:outlineLvl w:val=\"\(level)\"/>",
                             "<w:b/><w:color w:val=\"\(color)\"/><w:sz w:val=\"\(size)\"/><w:szCs w:val=\"\(size)\"/>")
        }
        xml += paragraph("Quote", "Quote", "<w:pBdr><w:left w:val=\"single\" w:sz=\"18\" w:space=\"8\" w:color=\"BCD6F0\"/></w:pBdr>", "<w:color w:val=\"5F6370\"/>", next: nil)
        xml += paragraph("CodeBlock", "Code Block", "<w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F6F7F8\"/><w:spacing w:line=\"264\" w:lineRule=\"auto\"/>",
                         mono + "<w:sz w:val=\"18\"/><w:szCs w:val=\"18\"/>", next: nil)
        xml += "<w:style w:type=\"character\" w:styleId=\"CodeText\"><w:name w:val=\"Code Text\"/><w:rPr>\(mono)<w:color w:val=\"9A3B52\"/><w:sz w:val=\"20\"/><w:shd w:val=\"clear\" w:color=\"auto\" w:fill=\"F1F1EF\"/></w:rPr></w:style>"
        return xml + "</w:styles>"
    }

    private static func text(_ value: String) -> String { "<w:t xml:space=\"preserve\">\(escape(value))</w:t>" }

    /// 去掉 XML 不允许的控制字符，否则 Word 会报文件损坏
    static func escape(_ value: String) -> String {
        var result = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "\t", "\n", "\r": result.unicodeScalars.append(scalar)
            default: if scalar.value >= 0x20, scalar.value != 0xFFFE, scalar.value != 0xFFFF { result.unicodeScalars.append(scalar) }
            }
        }
        return result
    }
}

/// 最小的 ZIP 写入器，只用于 docx
struct ZipWriter {
    private var output = Data()
    private var directory = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ text: String) { add(name, Data(text.utf8), compress: true) }

    mutating func add(_ name: String, _ data: Data, compress: Bool) {
        let packed = compress ? (try? (data as NSData).compressed(using: .zlib) as Data) : nil
        let body = packed ?? data
        let offset = UInt32(output.count)
        var entry = Data()
        entry.append(20 as UInt16) // 需要的版本
        entry.append(0 as UInt16)
        entry.append((packed == nil ? 0 : 8) as UInt16)
        entry.append(0 as UInt16) // 时间固定为 1980-01-01，相同内容得到相同文件
        entry.append(0x21 as UInt16)
        entry.append(Self.checksum(data))
        entry.append(UInt32(body.count))
        entry.append(UInt32(data.count))
        entry.append(UInt16(name.utf8.count))
        entry.append(0 as UInt16)
        output.append(0x0403_4b50 as UInt32)
        output.append(entry)
        output.append(Data(name.utf8))
        output.append(body)
        directory.append(0x0201_4b50 as UInt32)
        directory.append(20 as UInt16)
        directory.append(entry)
        directory.append(Data(count: 6)) // 注释长度、磁盘号、内部属性
        directory.append(0 as UInt32)
        directory.append(offset)
        directory.append(Data(name.utf8))
        count += 1
    }

    func finish() -> Data {
        var result = output
        result.append(directory)
        result.append(0x0605_4b50 as UInt32)
        result.append(0 as UInt32)
        result.append(count)
        result.append(count)
        result.append(UInt32(directory.count))
        result.append(UInt32(output.count))
        result.append(0 as UInt16)
        return result
    }

    private static let table: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    static func checksum(_ data: Data) -> UInt32 {
        ~data.reduce(~0) { crc, byte in table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
