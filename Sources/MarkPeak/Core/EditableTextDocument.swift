import SwiftUI
import os
import UniformTypeIdentifiers

/// Swift String 的相等比较会折叠不同的 Unicode 写法，跨编辑器替换范围必须逐字节对应。
struct MarkdownSource: Equatable {
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

extension UTType {
    static let markdownText = UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
}

struct EditableTextDocument: FileDocument {
    static var readableContentTypes: [UTType] { textTypes }
    static var writableContentTypes: [UTType] { textTypes }

    // Every mutation and external reload gets a distinct token, even after undo.
    private static let sequence = OSAllocatedUnfairLock(initialState: UInt64.zero)
    static func nextVersion() -> UInt64 { sequence.withLock { $0 &+= 1; return $0 } }
    private(set) var sourceVersion = nextVersion()
    var text: String { didSet { sourceVersion = Self.nextVersion() } }
    mutating func applyVisualEdit(_ value: String, version: UInt64) {
        text = value
        sourceVersion = version
    }
    private(set) var format = Format(encoding: .utf8)

    struct Format: Equatable {
        let encoding: String.Encoding
        var bom = Data()
        /// 全文统一使用 CRLF 的文件：编辑时用 LF，保存时还原。混用换行符的文件保持原样
        var crlf = false

        func bytes(for text: String) throws -> Data {
            guard let bytes = text.data(using: encoding) else {
                throw CocoaError(.fileWriteInapplicableStringEncoding)
            }
            return bytes
        }
    }

    private static let utf8BOM = Format(encoding: .utf8, bom: Data([0xef, 0xbb, 0xbf]))
    private static let utf16LE = Format(encoding: .utf16LittleEndian, bom: Data([0xff, 0xfe]))
    private static let utf16BE = Format(encoding: .utf16BigEndian, bom: Data([0xfe, 0xff]))
    private static let utf32LE = Format(encoding: .utf32LittleEndian, bom: Data([0xff, 0xfe, 0, 0]))
    private static let utf32BE = Format(encoding: .utf32BigEndian, bom: Data([0, 0, 0xfe, 0xff]))
    static let chinese = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    private static let gb18030 = Format(encoding: chinese)
    /// 超过这个大小的纯文本不读进内存，只读浏览
    static let editLimit = 5 * 1024 * 1024
    static let tableLimit = 100 * 1024 * 1024
    /// 不当文本编辑：太大，或者内容其实不是文本
    enum Refusal { case oversized, binary }
    private(set) var refusal: Refusal?

    init(text: String = "") {
        self.text = text
    }

    /// 从模板新建时先放在这里，由下一篇新文稿取走
    private static let template = OSAllocatedUnfairLock<(text: String, type: UTType)?>(initialState: nil)
    static func useTemplate(_ text: String, type: UTType = .markdownText) { template.withLock { $0 = (text, type) } }
    static func blank() -> EditableTextDocument {
        let found = template.withLock { value in
            defer { value = nil }
            return value
        }
        var document = EditableTextDocument(text: found?.text ?? "")
        if let type = found?.type, type != .markdownText { document.untitledType = type }
        return document
    }
    /// 还没保存的非 Markdown 文稿（剪贴板里的 JSON、代码等），决定用哪个引擎打开
    private(set) var untitledType: UTType?

    init(configuration: ReadConfiguration) throws {
        let kind = FileKindRouter.kind(named: configuration.file.filename ?? "")
        let size = (configuration.file.fileAttributes[FileAttributeKey.size.rawValue] as? NSNumber)?.intValue ?? 0
        let limit = kind == .spreadsheet ? Self.tableLimit : Self.editLimit
        if kind != .markdown, size > limit {
            self.init(text: "")
            refusal = .oversized
            return
        }
        guard configuration.file.isRegularFile, let data = configuration.file.regularFileContents else {
            self.init(text: "")
            refusal = .binary
            return
        }
        do { try self.init(data: data) } catch {
            // 扩展名像文本，内容不是（如 .ts 视频）：交给其他引擎显示
            guard kind != .markdown else { throw error }
            self.init(text: "")
            refusal = .binary
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard refusal == nil else { throw CocoaError(.fileWriteNoPermission) }
        let data = try encoded()
        OwnWrites.note(data, format: format)
        return FileWrapper(regularFileWithContents: data)
    }

    init(data: Data) throws {
        // UTF-32LE 的 BOM 包含 UTF-16LE 的 BOM，优先匹配较长的标记。
        if let marked = [Self.utf32LE, Self.utf32BE, Self.utf16LE, Self.utf16BE, Self.utf8BOM]
            .first(where: { data.starts(with: $0.bom) }) {
            format = marked
            let payload = data.dropFirst(marked.bom.count)
            if let decoded = Self.losslessText(payload, format: marked) {
                (text, format.crlf) = Self.unifiedLineBreaks(decoded)
                return
            }
        } else if !data.withUnsafeBytes({ (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return false }
            return memchr(base, 0, bytes.count) != nil
        }) {
            if let decoded = Self.losslessText(data, format: format) {
                (text, format.crlf) = Self.unifiedLineBreaks(decoded)
                return
            }
            if let decoded = Self.losslessText(data, format: Self.gb18030) {
                format = Self.gb18030
                (text, format.crlf) = Self.unifiedLineBreaks(decoded)
                return
            }
        }
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }

    func encoded() throws -> Data { try Self.encoded(text, as: format) }
    static func encoded(_ text: String, as format: Format) throws -> Data {
        try format.bom + format.bytes(for: format.crlf ? restoredLineBreaks(text) : text)
    }

    /// 逐字节处理：Swift 把 \r\n 当作一个字符，按字符查找会漏掉与组合符号相邻的换行
    private static func unifiedLineBreaks(_ text: String) -> (String, Bool) {
        var output: [UInt8] = []
        output.reserveCapacity(text.utf8.count)
        var previous: UInt8 = 0
        var found = false
        for byte in text.utf8 {
            // 出现单独的 CR 或 LF 就是混用，不做转换
            if (byte == 10) != (previous == 13) { return (text, false) }
            if byte == 10 {
                output[output.count - 1] = 10
                found = true
            } else {
                output.append(byte)
            }
            previous = byte
        }
        guard found, previous != 13 else { return (text, false) }
        return (String(decoding: output, as: UTF8.self), true)
    }

    private static func restoredLineBreaks(_ text: String) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(text.utf8.count + text.utf8.count / 32)
        var previous: UInt8 = 0
        for byte in text.utf8 {
            // 粘贴进来的内容可能本来就带 CRLF
            if byte == 10, previous != 13 { output.append(13) }
            output.append(byte)
            previous = byte
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func losslessText(_ data: Data, format: Format) -> String? {
        if format.encoding == .utf8 {
            // 校验 UTF-8，保留正文开头的 U+FEFF，不接受用替代字符修补的输入。
            return data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                let text = String(decoding: bytes, as: UTF8.self)
                guard text.utf8.count == bytes.count else { return nil }
                guard let source = bytes.baseAddress, !bytes.isEmpty else { return text }
                let same = text.utf8.withContiguousStorageIfAvailable { buffer in
                    buffer.baseAddress.map { memcmp($0, source, buffer.count) == 0 } ?? false
                } ?? text.utf8.elementsEqual(bytes)
                return same ? text : nil
            }
        }
        guard let text = String(data: data, encoding: format.encoding), (try? format.bytes(for: text)) == data else {
            return nil
        }
        return text
    }
}
