import AppKit
import ImageIO
import PDFKit

/// 侧栏只把当前列表传进来，按屏幕顺序打印。对比仍沿用点选顺序。
struct FolderSelection {
    private(set) var marked: [URL] = []
    private var anchor: URL?
    private var members = Set<URL>()

    func contains(_ url: URL) -> Bool { members.contains(url) }

    mutating func toggle(_ url: URL) {
        if members.insert(url).inserted { marked.append(url) } else {
            members.remove(url)
            marked.removeAll { $0 == url }
        }
        anchor = url
    }

    mutating func extend(to url: URL, in files: [URL], current: URL?) {
        guard let end = files.firstIndex(of: url) else { return }
        let start = (anchor ?? current).flatMap { files.firstIndex(of: $0) } ?? 0
        anchor = files[start]
        for file in files[min(start, end)...max(start, end)] where members.insert(file).inserted { marked.append(file) }
    }

    mutating func addGroup(_ files: [URL]) {
        for file in files where members.insert(file).inserted { marked.append(file) }
        if let first = files.first { anchor = first }
    }

    mutating func toggleGroup(_ files: [URL]) {
        let added = files.filter { !members.contains($0) }
        members.formSymmetricDifference(files)
        marked.removeAll { !members.contains($0) }
        marked += added
        if let first = files.first { anchor = first }
    }

    mutating func selectAll(_ files: [URL]) {
        marked = files
        members = Set(files)
        anchor = files.first
    }

    mutating func retainVisible(_ files: [URL]) {
        let visible = Set(files)
        members.formIntersection(visible)
        marked.removeAll { !visible.contains($0) }
        if let anchor, !visible.contains(anchor) { self.anchor = nil }
    }

    func ordered(in files: [URL]) -> [URL] {
        guard !marked.isEmpty else { return [] }
        return files.filter(members.contains)
    }
}

/// 逐页写到临时文件，合成一次系统打印任务。只用磁盘上已保存的版本。
struct FolderPrint {
    let data: Data?
    let pageCount: Int
    let skipped: [String]

    static func supports(_ url: URL) -> Bool {
        switch FileKindRouter.kind(named: url.lastPathComponent) {
        case .pdf: return true
        case .image: return url.pathExtension.lowercased() != "svg"
        default: return false
        }
    }

    private static let failure = PDFFiles.Failure(message: "无法生成完整的打印预览，请检查磁盘空间或减少选中的文件。")

    /// 非主线程串行解码，避免大批照片同时驻留内存。映射后即可删除临时文件。
    static func prepare(_ files: [URL]) async throws -> FolderPrint {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("AnyPeak-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: output) }
        guard let context = CGContext(output as CFURL, mediaBox: nil, nil) else { throw failure }
        var pages = 0, skipped: [String] = []
        for url in files {
            try Task.checkCancellation()
            do {
                pages += try autoreleasepool {
                    guard supports(url) else { throw PDFFiles.Failure(message: "暂不支持此格式") }
                    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                        throw PDFFiles.Failure(message: "文件不可用")
                    }
                    if url.pathExtension.lowercased() == "pdf" { return try appendPDF(url, to: context) }
                    return try appendImage(url, to: context)
                }
            } catch let error as PDFFiles.Failure {
                skipped.append("\(url.lastPathComponent)（\(error.message)）")
            }
        }
        context.closePDF()
        try Task.checkCancellation()
        guard pages > 0 else { return FolderPrint(data: nil, pageCount: 0, skipped: skipped) }
        let data = try Data(contentsOf: output, options: .alwaysMapped)
        guard PDFDocument(data: data)?.pageCount == pages else { throw failure }
        return FolderPrint(data: data, pageCount: pages, skipped: skipped)
    }

    private static func appendPDF(_ url: URL, to context: CGContext) throws -> Int {
        let unreadable = PDFFiles.Failure(message: "无法读取 PDF")
        guard let document = PDFDocument(url: url) else { throw unreadable }
        guard !document.isLocked else { throw PDFFiles.Failure(message: "需要解锁") }
        guard document.allowsPrinting || document.permissionsStatus == .owner else { throw PDFFiles.Failure(message: "不允许打印") }
        guard document.pageCount > 0 else { throw unreadable }
        // 先确认整份文件能分页，避免只打印到损坏页之前。
        let pages = try (0..<document.pageCount).map { index -> PDFPage in
            try Task.checkCancellation()
            guard let page = document.page(at: index), !page.bounds(for: .cropBox).isEmpty else { throw unreadable }
            return page
        }
        for page in pages {
            try Task.checkCancellation()
            autoreleasepool {
                let size = page.bounds(for: .cropBox).size
                let turned = page.rotation % 180 != 0
                beginPage(turned ? CGSize(width: size.height, height: size.width) : size, in: context)
                for annotation in page.annotations where !annotation.shouldPrint { annotation.shouldDisplay = false }
                page.draw(with: .cropBox, to: context)
                context.endPDFPage()
            }
        }
        return pages.count
    }

    private static func appendImage(_ url: URL, to context: CGContext) throws -> Int {
        let pair = url.pathExtension.lowercased() == "livp" ? try? LivePair.unpack(url) : nil
        defer { withExtendedLifetime(pair) {} }
        guard let source = CGImageSourceCreateWithURL((pair?.still ?? url) as CFURL, nil),
              CGImageSourceGetCount(source) > 0 else { throw PDFFiles.Failure(message: "无法读取图片") }
        if CGImageSourceGetType(source) as String? == "public.jpeg", !hasJPEGEnd(pair?.still ?? url) {
            throw PDFFiles.Failure(message: "JPEG 数据不完整")
        }
        let info = ImageDecoder.info(source)
        // 每张照片一页。动图和实况照片取静态画面，按拍摄方向转正。
        guard let image = ImageDecoder.preview(source, info, limit: 4096) else { throw PDFFiles.Failure(message: "无法解码图片") }
        let size = CGSize(width: image.width, height: image.height)
        beginPage(size, in: context)
        context.draw(image, in: CGRect(origin: .zero, size: size))
        context.endPDFPage()
        return 1
    }

    /// ImageIO 可能用灰块填充未下载完的 JPEG，仍返回解码成功。跳过 EXIF 缩略图，
    /// 在主图扫描数据后找结束标记；实况照片等允许在标记后继续附加其他数据。
    private static func hasJPEGEnd(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.starts(with: [0xff, 0xd8]) else { return false }
        if data.suffix(2).elementsEqual([0xff, 0xd9]) { return true }
        var at = 2
        while at + 3 < data.count, data[at] == 0xff {
            if data[at + 1] == 0xff { at += 1; continue }
            let length = Int(data[at + 2]) * 256 + Int(data[at + 3])
            guard length >= 2, at + 2 + length <= data.count else { return false }
            let scan = data[at + 1] == 0xda
            at += 2 + length
            if scan { return data.range(of: Data([0xff, 0xd9]), in: at..<data.count) != nil }
        }
        return false
    }

    private static func beginPage(_ size: CGSize, in context: CGContext) {
        var box = CGRect(origin: .zero, size: size)
        let media = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
        context.beginPDFPage([kCGPDFContextMediaBox: media] as CFDictionary)
    }

    @MainActor func operation(title: String) throws -> NSPrintOperation {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .fit
        guard let data, let document = PDFDocument(data: data),
              let operation = document.printOperation(for: info, scalingMode: .pageScaleToFit, autoRotate: true) else { throw Self.failure }
        operation.jobTitle = title
        operation.showsPrintPanel = true
        return operation
    }
}
