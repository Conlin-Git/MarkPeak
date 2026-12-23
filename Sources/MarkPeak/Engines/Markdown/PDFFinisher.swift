import AppKit
import PDFKit

struct PDFOptions: Equatable {
    enum Paper: String, CaseIterable, Identifiable {
        case a4, a3, a5, b5, letter, legal
        var id: String { rawValue }
        var title: String {
            switch self {
            case .a4: return "A4"
            case .a3: return "A3"
            case .a5: return "A5"
            case .b5: return "B5"
            case .letter: return "Letter"
            case .legal: return "Legal"
            }
        }
        var size: NSSize {
            switch self {
            case .a4: return NSSize(width: 595.28, height: 841.89)
            case .a3: return NSSize(width: 841.89, height: 1190.55)
            case .a5: return NSSize(width: 419.53, height: 595.28)
            case .b5: return NSSize(width: 498.9, height: 708.66)
            case .letter: return NSSize(width: 612, height: 792)
            case .legal: return NSSize(width: 612, height: 1008)
            }
        }
    }

    var paper = Paper.a4
    var pageNumbers = true
    var bookmarks = true

    init() {}

    init(defaults: UserDefaults) {
        paper = Paper(rawValue: defaults.string(forKey: "pdfPaper") ?? "") ?? .a4
        pageNumbers = defaults.object(forKey: "pdfPageNumbers") as? Bool ?? true
        bookmarks = defaults.object(forKey: "pdfBookmarks") as? Bool ?? true
    }

    func save(to defaults: UserDefaults) {
        defaults.set(paper.rawValue, forKey: "pdfPaper")
        defaults.set(pageNumbers, forKey: "pdfPageNumbers")
        defaults.set(bookmarks, forKey: "pdfBookmarks")
    }

    var printInfo: NSPrintInfo {
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.orientation = .portrait
        info.paperSize = paper.size
        // 小开本用窄一些的页边距
        let ratio = min(1, paper.size.width / 595.28)
        info.topMargin = (54 * ratio).rounded()
        info.bottomMargin = (54 * ratio).rounded()
        info.leftMargin = (50 * ratio).rounded()
        info.rightMargin = (50 * ratio).rounded()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        return info
    }
}

/// 给系统打印出的 PDF 加书签、页码和页内跳转，并去掉用来定位的隐藏链接。
enum PDFFinisher {
    struct Target {
        let id: String
        /// 标题级别，0 表示脚注等只用于跳转的位置
        let level: Int
        let title: String
    }

    struct Failure: LocalizedError {
        var errorDescription: String? { "无法处理生成的 PDF。" }
    }

    static func finish(_ file: URL, targets: [Target], options: PDFOptions, title: String, template: URL) throws -> Data {
        guard let source = PDFDocument(url: file), source.pageCount > 0 else { throw Failure() }
        var places: [Int: (page: Int, point: CGPoint)] = [:]
        var links: [Int: [(rect: CGRect, url: URL)]] = [:]
        for number in 0..<source.pageCount {
            for note in source.page(at: number)?.annotations ?? [] {
                guard let url = (note.action as? PDFActionURL)?.url ?? note.url else { continue }
                if url.absoluteString.hasPrefix(ExportPage.targetOrigin) {
                    guard let index = Int(url.lastPathComponent), places[index] == nil else { continue }
                    places[index] = (number, CGPoint(x: 0, y: note.bounds.maxY + 6))
                } else {
                    links[number, default: []].append((note.bounds, url))
                }
            }
        }
        let names = Dictionary(targets.enumerated().filter { !$0.element.id.isEmpty && places[$0.offset] != nil }.map { ($0.element.id, $0.offset) },
                               uniquingKeysWith: { first, _ in first })

        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: nil, [kCGPDFContextTitle: title, kCGPDFContextCreator: AppBrand.displayName] as CFDictionary)
        else { throw Failure() }
        for number in 0..<source.pageCount {
            guard let page = source.page(at: number)?.pageRef else { throw Failure() }
            var box = page.getBoxRect(.mediaBox)
            context.beginPDFPage([kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            context.drawPDFPage(page)
            for (index, place) in places where place.page == number {
                context.addDestination("t\(index)" as CFString, at: place.point)
            }
            for link in links[number] ?? [] {
                // 页内链接打印后变成指向模板文件的地址
                if link.url.isFileURL, link.url.path == template.standardizedFileURL.path || link.url.path == template.path {
                    if let id = link.url.fragment(percentEncoded: false), let index = names[id] {
                        context.setDestination("t\(index)" as CFString, for: link.rect)
                    }
                } else {
                    context.setURL(link.url as CFURL, for: link.rect)
                }
            }
            if options.pageNumbers { drawNumber("\(number + 1) / \(source.pageCount)", in: box, context) }
            context.endPDFPage()
        }
        context.closePDF()

        guard options.bookmarks, targets.contains(where: { $0.level > 0 }), let result = PDFDocument(data: data as Data) else {
            return PDFTextRepair.repair(data as Data)
        }
        let root = PDFOutline()
        var stack: [(level: Int, node: PDFOutline)] = [(0, root)]
        for (index, target) in targets.enumerated() where target.level > 0 {
            guard let place = places[index], let page = result.page(at: place.page) else { continue }
            let node = PDFOutline()
            node.label = target.title
            node.destination = PDFDestination(page: page, at: place.point)
            while stack.count > 1, stack[stack.count - 1].level >= target.level { stack.removeLast() }
            let parent = stack[stack.count - 1].node
            parent.insertChild(node, at: parent.numberOfChildren)
            stack.append((target.level, node))
        }
        for index in 0..<root.numberOfChildren { root.child(at: index)?.isOpen = true }
        result.outlineRoot = root
        return PDFTextRepair.repair(result.dataRepresentation() ?? data as Data)
    }

    private static func drawNumber(_ text: String, in box: CGRect, _ context: CGContext) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor(srgbRed: 0.45, green: 0.46, blue: 0.5, alpha: 1),
        ]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        context.saveGState()
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: box.midX - width / 2, y: box.minY + 24)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
