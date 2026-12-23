import SwiftUI

/// 文本文稿：按扩展名选择引擎。新建的文稿总是 Markdown
struct TextDocumentView: View {
    @Binding var document: EditableTextDocument
    let fileURL: URL?

    var body: some View {
        switch fileURL.map(FileKindRouter.kind) ?? (document.untitledType == nil ? .markdown : .plainText) {
        case .markdown: MarkdownView(document: $document, fileURL: fileURL)
        case _ where document.refusal != nil: ViewerContent(url: fileURL!)
        case .spreadsheet: SheetViewer(url: fileURL!, document: $document)
        case .webDocument: WebDocViewer(url: fileURL!, document: $document)
        case .structuredData: DataViewer(url: fileURL!, document: $document)
        default: PlainTextView(document: $document, fileURL: fileURL, untitledExtension: document.untitledType?.preferredFilenameExtension)
        }
    }
}

/// 其他文件
struct AssetDocumentView: View {
    let fileURL: URL?

    var body: some View {
        if let fileURL { ViewerContent(url: fileURL) } else { ContentUnavailableView("无法读取文件", systemImage: "questionmark.folder") }
    }
}

/// 按种类选择引擎。压缩包里取出的文件也用它显示
struct ViewerContent: View {
    let url: URL

    var body: some View {
        switch FileKindRouter.kind(of: url) {
        case .plainText, .markdown: ReadOnlyText(url: url).id(url)
        case .pdf: PDFViewer(url: url)
        case .image: ImageViewer(url: url)
        case .spreadsheet: SheetViewer(url: url)
        case .word: WordViewer(url: url)
        case .media: MediaViewer(url: url)
        case .archive: ArchiveViewer(url: url)
        case .webDocument: WebDocViewer(url: url)
        case .structuredData: DataViewer(url: url)
        case .quickLook: QuickLookViewer(url: url)
        }
    }
}

/// 系统没有登记类型的文本文件，以及压缩包里的文本：只读显示
private struct ReadOnlyText: View {
    let url: URL
    @State private var document: EditableTextDocument?
    @State private var failed = false

    var body: some View {
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > EditableTextDocument.editLimit {
            LargeTextView(url: url)
        } else if let document {
            PlainTextView(document: .constant(document), fileURL: url, editable: false)
        } else if failed {
            QuickLookViewer(url: url)
        } else {
            Color.clear.task {
                document = await Task.detached { try? EditableTextDocument(data: Data(contentsOf: url)) }.value
                failed = document == nil
            }
        }
    }
}
