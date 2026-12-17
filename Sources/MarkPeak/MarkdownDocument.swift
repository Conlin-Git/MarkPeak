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

struct MarkdownDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.markdownText] }
    static var writableContentTypes: [UTType] { [.markdownText] }

    // Every mutation and external reload gets a distinct token, even after undo.
    private static let sequence = OSAllocatedUnfairLock(initialState: UInt64.zero)
    static func nextVersion() -> UInt64 { sequence.withLock { $0 &+= 1; return $0 } }
    private(set) var sourceVersion = nextVersion()
    var text: String { didSet { sourceVersion = Self.nextVersion() } }
    mutating func applyVisualEdit(_ value: String, version: UInt64) {
        text = value
        sourceVersion = version
    }
    private var format = Format(encoding: .utf8)

    private struct Format {
        let encoding: String.Encoding
        var bom = Data()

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
    private static let gb18030 = Format(encoding: String.Encoding(rawValue:
        CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))

    init(text: String = "") {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try self.init(data: data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(regularFileWithContents: encoded())
    }

    init(data: Data) throws {
        // UTF-32LE 的 BOM 包含 UTF-16LE 的 BOM，优先匹配较长的标记。
        if let marked = [Self.utf32LE, Self.utf32BE, Self.utf16LE, Self.utf16BE, Self.utf8BOM]
            .first(where: { data.starts(with: $0.bom) }) {
            format = marked
            let payload = data.dropFirst(marked.bom.count)
            if let decoded = Self.losslessText(payload, format: marked) {
                text = decoded
                return
            }
        } else if !data.contains(0) {
            if let decoded = Self.losslessText(data, format: format) {
                text = decoded
                return
            }
            if let decoded = Self.losslessText(data, format: Self.gb18030) {
                format = Self.gb18030
                text = decoded
                return
            }
        }
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }

    func encoded() throws -> Data {
        try format.bom + format.bytes(for: text)
    }

    private static func losslessText(_ data: Data, format: Format) -> String? {
        if format.encoding == .utf8 {
            // 保留正文开头的 U+FEFF，并通过逐字节比较拒绝被替换过的输入。
            let text = String(decoding: data, as: UTF8.self)
            return text.utf8.elementsEqual(data) ? text : nil
        }
        guard let text = String(data: data, encoding: format.encoding), (try? format.bytes(for: text)) == data else {
            return nil
        }
        return text
    }
}
