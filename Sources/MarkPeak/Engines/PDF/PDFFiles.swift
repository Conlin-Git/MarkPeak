import AppKit
import PDFKit

/// PDF 的写盘、签名固化、移除密码和导出。只处理文档，不涉及界面，可以在后台执行
enum PDFFiles {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        static let write = Failure(message: "无法写入 PDF，原文件没有改动。")
    }

    struct Options {
        /// 打开加密文件时用的密码，处理中间文件时还要用它解锁
        var password: String?
        /// 把签名和印章画进页面内容
        var flattens = false
        var removesPassword = false
        var expected: FileRevision?
    }

    /// 先写到同一磁盘的临时位置，确认能重新打开再替换，中途失败时原文件不受影响。
    /// 加密文件默认沿用原来的密码和权限
    static func save(_ document: PDFDocument, to url: URL, options: Options = Options()) throws {
        try finish(draft(document, for: url), to: url, options: options)
    }

    /// 写在临时位置、还没有替换原文件的一份。写成后不再用到窗口里的文档
    struct Draft {
        let folder: URL
        let pageCount: Int
        var file: URL { folder.appendingPathComponent("1.pdf") }
    }

    static func draft(_ document: PDFDocument, for url: URL) throws -> Draft {
        let files = FileManager.default
        let draft = Draft(folder: try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true), pageCount: document.pageCount)
        guard document.write(to: draft.file) else {
            try? files.removeItem(at: draft.folder)
            throw Failure.write
        }
        return draft
    }

    static func finish(_ draft: Draft, to url: URL, options: Options) throws {
        let files = FileManager.default, folder = draft.folder
        defer { try? files.removeItem(at: folder) }
        var output = draft.file
        if options.flattens || options.removesPassword {
            // 在另一份文档上处理，窗口里正在显示的那份不变
            var copy = try reopen(output, password: options.password)
            var used: [PDFDocument] = [copy]
            if options.flattens { used += try flatten(copy) }
            if options.removesPassword { copy = rebuilt(copy) }
            output = folder.appendingPathComponent("2.pdf")
            guard withExtendedLifetime(used, { copy.write(to: output) }) else { throw Failure.write }
        }
        guard try reopen(output, password: options.password).pageCount == draft.pageCount else { throw Failure.write }
        try options.expected?.check(url)
        if files.fileExists(atPath: url.path) { _ = try files.replaceItemAt(url, withItemAt: output) } else { try files.moveItem(at: output, to: url) }
    }

    private static func reopen(_ url: URL, password: String?) throws -> PDFDocument {
        guard let document = PDFDocument(url: url) else { throw Failure.write }
        // 只设了权限密码的文件不解锁也能打开，但改不了，固化会悄悄失效
        if document.isEncrypted, let password { document.unlock(withPassword: password) }
        guard !document.isLocked else { throw Failure.write }
        return document
    }

    // MARK: 固化

    /// 含有签名或印章的页面重画一遍：原内容照抄，签名画在上面，文字仍可选中。其余批注和链接移到新页，文件原有的图章也不固化。
    /// 返回的文档要保留到写盘结束，新页面的内容在它们里面
    static func flatten(_ document: PDFDocument) throws -> [PDFDocument] {
        let signed = (0..<document.pageCount).filter { document.page(at: $0)?.annotations.contains(where: \.isSignature) == true }
        guard !signed.isEmpty else { return [] }
        let jumps = jumps(document)
        var used: [PDFDocument] = []
        for index in signed {
            guard let page = document.page(at: index) else { continue }
            let turn = page.rotation
            page.rotation = 0 // 批注绘制时会带上页面旋转，而页面内容是按未旋转的坐标写的
            guard let holder = burned(page, page.annotations.filter(\.isSignature)), let flat = holder.page(at: 0) else { throw Failure(message: "第 \(index + 1) 页无法固化签名，原文件没有改动。") }
            used.append(holder)
            flat.rotation = turn
            for annotation in page.annotations where !annotation.isSignature && annotation.type != "Popup" { transfer(annotation, from: page, to: flat) }
            document.removePage(at: index)
            document.insert(flat, at: index)
        }
        jumps.forEach { $0() }
        return used
    }

    /// 便签的弹出窗口是另一条批注，加入页面时系统会自动补一个，原来的要先拿掉，否则每固化一次就多一个
    private static func transfer(_ annotation: PDFAnnotation, from page: PDFPage, to flat: PDFPage) {
        let popup = annotation.popup
        popup.map(page.removeAnnotation)
        page.removeAnnotation(annotation)
        flat.addAnnotation(annotation)
        if let popup, annotation.popup == nil {
            flat.addAnnotation(popup)
            annotation.popup = popup
        }
    }

    private static func burned(_ page: PDFPage, _ stamps: [PDFAnnotation]) -> PDFDocument? {
        let data = NSMutableData()
        guard let content = page.pageRef, let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
        let boxes: [(CFString, PDFDisplayBox)] = [(kCGPDFContextMediaBox, .mediaBox), (kCGPDFContextCropBox, .cropBox), (kCGPDFContextBleedBox, .bleedBox),
                                                  (kCGPDFContextTrimBox, .trimBox), (kCGPDFContextArtBox, .artBox)]
        let info = boxes.map { key, box in
            var rect = page.bounds(for: box)
            return (key, Data(bytes: &rect, count: MemoryLayout<CGRect>.size))
        }
        context.beginPDFPage(Dictionary(uniqueKeysWithValues: info) as CFDictionary)
        context.saveGState()
        context.drawPDFPage(content)
        context.restoreGState()
        for stamp in stamps {
            context.saveGState()
            stamp.draw(with: .mediaBox, in: context)
            context.restoreGState()
        }
        context.endPDFPage()
        context.closePDF()
        return PDFDocument(data: data as Data)
    }

    /// 页面对象换掉后，目录和页内链接会失去去处，都变成跳到第一页。换之前按页码记下，换好后逐个执行，指回同一页
    private static func jumps(_ document: PDFDocument) -> [() -> Void] {
        var result: [() -> Void] = []
        func note(_ destination: PDFDestination?, _ set: @escaping (PDFDestination) -> Void) {
            guard let destination, let page = destination.page else { return }
            let index = document.index(for: page), point = destination.point
            guard index != NSNotFound else { return }
            result.append { document.page(at: index).map { set(PDFDestination(page: $0, at: point)) } }
        }
        document.outlineRoot?.forEachDescendant { node in note(node.destination) { node.destination = $0 } }
        for index in 0..<document.pageCount {
            for link in document.page(at: index)?.annotations ?? [] { note(link.jump) { link.jump = $0 } }
        }
        return result
    }

    // MARK: 复制页面

    /// 复制页面时系统会丢掉页内链接的去处，保存后都跳到第一页。去处也在这些页里的指向副本，不在的去掉链接
    static func copies(_ pages: [PDFPage]) -> [PDFPage] {
        let copies = pages.map { $0.copy() as? PDFPage ?? $0 }
        let map = Dictionary(zip(pages.map(ObjectIdentifier.init), copies), uniquingKeysWith: { first, _ in first })
        for (page, copy) in zip(pages, copies) {
            for (old, new) in zip(page.annotations, copy.annotations) {
                guard let jump = old.jump, let target = jump.page else { continue }
                if let target = map[ObjectIdentifier(target)] { new.jump = PDFDestination(page: target, at: jump.point) } else { copy.removeAnnotation(new) }
            }
        }
        return copies
    }

    /// 写回加密文档时系统总会保留密码，复制到新文档才能去掉
    static func rebuilt(_ document: PDFDocument) -> PDFDocument {
        let result = PDFDocument(), pages = (0..<document.pageCount).compactMap(document.page(at:))
        let copies = copies(pages)
        for (index, page) in copies.enumerated() { result.insert(page, at: index) }
        result.documentAttributes = document.documentAttributes
        func clone(_ node: PDFOutline) -> PDFOutline {
            let copy = PDFOutline()
            copy.label = node.label
            if let destination = node.destination, let page = destination.page {
                let index = document.index(for: page)
                if copies.indices.contains(index) { copy.destination = PDFDestination(page: copies[index], at: destination.point) }
            } else if let action = node.action { copy.action = action }
            for index in 0..<node.numberOfChildren { node.child(at: index).map { copy.insertChild(clone($0), at: index) } }
            copy.isOpen = node.isOpen
            return copy
        }
        result.outlineRoot = document.outlineRoot.map(clone)
        return result
    }

    static func export(_ pages: [PDFPage], to url: URL) throws {
        let result = PDFDocument()
        for (index, page) in copies(pages).enumerated() { result.insert(page, at: index) }
        try save(result, to: url)
    }
}

extension PDFDocument {
    /// 带有勾选框、单选框或按钮
    var hasButtons: Bool { (0..<pageCount).contains { page(at: $0)?.annotations.contains { $0.type == "Widget" && $0.widgetFieldType == .button } == true } }
}

extension PDFAnnotation {
    /// 页内链接的去处。PDF 里有两种写法，系统写盘时两种都写，要一起改
    var jump: PDFDestination? {
        get { type == "Link" ? [destination, (action as? PDFActionGoTo)?.destination].compactMap { $0 }.first { $0.page != nil } : nil }
        set {
            guard let newValue else { return }
            action = PDFActionGoTo(destination: newValue)
            destination = newValue
        }
    }
}

extension PDFOutline {
    func forEachDescendant(_ body: (PDFOutline) -> Void) {
        for index in 0..<numberOfChildren {
            guard let child = child(at: index) else { continue }
            body(child)
            child.forEachDescendant(body)
        }
    }
}
