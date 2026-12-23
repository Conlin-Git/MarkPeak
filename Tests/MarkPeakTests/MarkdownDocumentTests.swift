import Foundation
import XCTest
@testable import MarkPeak

final class MarkdownDocumentTests: XCTestCase {
    func testEditingPreservesEncodingBOMAndOriginalLineBreaks() throws {
        let gb18030 = String.Encoding(rawValue:
            CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let samples: [(encoding: String.Encoding, bom: [UInt8])] = [
            (.utf8, []), (.utf8, [0xef, 0xbb, 0xbf]),
            (.utf16LittleEndian, [0xff, 0xfe]), (.utf16BigEndian, [0xfe, 0xff]),
            (.utf32LittleEndian, [0xff, 0xfe, 0x00, 0x00]), (.utf32BigEndian, [0x00, 0x00, 0xfe, 0xff]),
            (gb18030, [])
        ]
        let original = "# 中文 😀\r\n马峰\nCafe\u{0301}\r"
        for sample in samples {
            let bom = Data(sample.bom)
            let input = bom + (try XCTUnwrap(original.data(using: sample.encoding)))
            var document = try EditableTextDocument(data: input)
            XCTAssertTrue(document.text.utf8.elementsEqual(original.utf8))
            XCTAssertEqual(try document.encoded(), input)
            document.text += "编辑"
            let expected = bom + (try XCTUnwrap((original + "编辑").data(using: sample.encoding)))
            XCTAssertEqual(try document.encoded(), expected)
        }
    }

    func testWindowsLineBreaksAreUnifiedAndRestored() throws {
        let original = "# 标题\r\n\u{0301}正文 😀\r\n\r\n结尾\r\n"
        for (bom, encoding) in [([UInt8](), String.Encoding.utf8), ([0xff, 0xfe], .utf16LittleEndian)] {
            let input = Data(bom) + (try XCTUnwrap(original.data(using: encoding)))
            var document = try EditableTextDocument(data: input)
            XCTAssertFalse(document.text.utf8.contains(13))
            XCTAssertEqual(try document.encoded(), input)
            // 编辑时新增的 LF 和粘贴进来的 CRLF 都按原文件的换行保存
            document.text += "新行\n粘贴\r\n"
            XCTAssertEqual(try document.encoded(), Data(bom) + (try XCTUnwrap((original + "新行\r\n粘贴\r\n").data(using: encoding))))
        }
        for mixed in ["a\r\nb\nc\r\n", "a\rb\r\n", "a\r\nb\r", "a\nb\n", "没有换行"] {
            let document = try EditableTextDocument(data: Data(mixed.utf8))
            XCTAssertTrue(document.text.utf8.elementsEqual(mixed.utf8), mixed.debugDescription)
            XCTAssertEqual(try document.encoded(), Data(mixed.utf8))
        }
    }

    func testOnlyOneBOMIsRemoved() throws {
        let input = Data([0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf, 65])
        let document = try EditableTextDocument(data: input)
        XCTAssertEqual(document.text, "\u{FEFF}A")
        XCTAssertEqual(try document.encoded(), input)
    }

    func testEmptyFilesAndMalformedInputs() throws {
        for input in [Data(), Data([0xff, 0xfe]), Data([0xef, 0xbb, 0xbf])] {
            let document = try EditableTextDocument(data: input)
            XCTAssertTrue(document.text.isEmpty)
            XCTAssertEqual(try document.encoded(), input)
        }
        for bytes: [UInt8] in [[0xff], [0x23, 0, 0x20, 0], [0xff, 0xfe, 0x23],
                               [0xfe, 0xff, 0xd8, 0x00], [0xef, 0xbb, 0xbf, 0xc0, 0xaf]] {
            XCTAssertThrowsError(try EditableTextDocument(data: Data(bytes)))
        }
    }
}
