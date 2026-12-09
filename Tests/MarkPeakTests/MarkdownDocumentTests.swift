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
            var document = try MarkdownDocument(data: input)
            XCTAssertTrue(document.text.utf8.elementsEqual(original.utf8))
            XCTAssertEqual(try document.encoded(), input)
            document.text += "编辑"
            let expected = bom + (try XCTUnwrap((original + "编辑").data(using: sample.encoding)))
            XCTAssertEqual(try document.encoded(), expected)
        }
    }

    func testOnlyOneBOMIsRemoved() throws {
        let input = Data([0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf, 65])
        let document = try MarkdownDocument(data: input)
        XCTAssertEqual(document.text, "\u{FEFF}A")
        XCTAssertEqual(try document.encoded(), input)
    }

    func testEmptyFilesAndMalformedInputs() throws {
        for input in [Data(), Data([0xff, 0xfe]), Data([0xef, 0xbb, 0xbf])] {
            let document = try MarkdownDocument(data: input)
            XCTAssertTrue(document.text.isEmpty)
            XCTAssertEqual(try document.encoded(), input)
        }
        for bytes: [UInt8] in [[0xff], [0x23, 0, 0x20, 0], [0xff, 0xfe, 0x23],
                               [0xfe, 0xff, 0xd8, 0x00], [0xef, 0xbb, 0xbf, 0xc0, 0xaf]] {
            XCTAssertThrowsError(try MarkdownDocument(data: Data(bytes)))
        }
    }
}
