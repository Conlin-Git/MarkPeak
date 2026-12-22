import Foundation
import XCTest
@testable import MarkPeak

final class ImageEmbedderTests: XCTestCase {
    private func inDirectory(_ test: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try test(directory)
    }

    func testExportAndClipboardProduceIdenticalUTF8AndBase64() throws {
        try inDirectory { directory in
            let chunkSize = 48 * 1024
            var tags = ["<p>马峰 🏔️</p>"]
            var expected = tags
            for length in [0, 1, chunkSize - 1, chunkSize, chunkSize + 1, chunkSize * 2 + 2] {
                let url = directory.appendingPathComponent("图&\(length).png")
                let bytes = Data((0..<length).map { UInt8(truncatingIfNeeded: $0) })
                try bytes.write(to: url)
                let source = url.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
                let original = "<IMG alt='示例' SRC='\(source)'>"
                let encoded = "<IMG alt='示例' SRC='data:image/png;base64,\(bytes.base64EncodedString())'>"
                tags += [original, original]
                expected += [encoded, encoded]
            }
            let body = tags.joined(separator: "\n")
            let html = expected.joined(separator: "\n")
            XCTAssertEqual(ImageEmbedder.clipboardHTML(body), Data(html.utf8))

            let page = directory.appendingPathComponent("export.html")
            for _ in 0..<2 { // 首次导出、覆盖现有文件
                try ImageEmbedder.writePage(header: "页首\n", body: body, footer: "\n页尾", to: page)
                XCTAssertEqual(try Data(contentsOf: page), Data("页首\n\(html)\n页尾".utf8))
            }
        }
    }

    func testUnembeddableSourcesPreservedAlongsideValidImages() throws {
        try inDirectory { directory in
            let oversized = directory.appendingPathComponent("large.png")
            try Data().write(to: oversized)
            let handle = try FileHandle(forWritingTo: oversized)
            try handle.truncate(atOffset: 20 * 1024 * 1024 + 1)
            try handle.close()
            let valid = directory.appendingPathComponent("present.png")
            try Data([0x66]).write(to: valid)
            let missing = directory.appendingPathComponent("missing.png")
            let unchanged = [missing.absoluteString, oversized.absoluteString, "data:image/png;base64,YQ==",
                             "https://example.test/image.png", "../relative.png"].map { "<img src=\"\($0)\">" }.joined()
            let body = unchanged + "<img src=\"\(valid.absoluteString)\">" + unchanged
            let expected = unchanged + "<img src=\"data:image/png;base64,Zg==\">" + unchanged
            XCTAssertEqual(ImageEmbedder.clipboardHTML(body), Data(expected.utf8))
        }
    }

    func testApostrophesInPathsAreEmbedded() throws {
        try inDirectory { directory in
            let folder = directory.appendingPathComponent("Conlin's 笔记", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let image = folder.appendingPathComponent("it's.png")
            try Data([0x66]).write(to: image)
            XCTAssertTrue(image.absoluteString.contains("'"))
            let missing = folder.appendingPathComponent("没有.png").absoluteString
            let body = "<p title='a'><img src=\"\(image.absoluteString)\" alt=\"it's\"> <img alt='x' src='\(image.absoluteString.replacingOccurrences(of: "'", with: "%27"))'> <img src=\"\(missing)\"></p>"
            let encoded = "data:image/png;base64,Zg=="
            let page = directory.appendingPathComponent("export.html")
            try ImageEmbedder.writePage(header: "", body: body, footer: "", originals: [image.absoluteString: "it's.png", missing: "没有.png"], to: page)
            XCTAssertEqual(try String(contentsOf: page, encoding: .utf8), "<p title='a'><img src=\"\(encoded)\" alt=\"it's\"> <img alt='x' src='\(encoded)'> <img src=\"没有.png\"></p>")
        }
    }

    func testOnlyImagesAreEmbedded() throws {
        try inDirectory { directory in
            let png = try XCTUnwrap(Data(base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII="))
            func file(_ name: String, _ data: Data) throws -> URL {
                let url = directory.appendingPathComponent(name)
                try data.write(to: url)
                return url
            }
            let secret = try file("id_rsa", Data("PRIVATE".utf8))
            let config = try file("config.json", Data("{}".utf8))
            // 图片扩展名的符号链接指向非图片文件
            let disguised = directory.appendingPathComponent("logo.png")
            try FileManager.default.createSymbolicLink(at: disguised, withDestinationURL: secret)
            for url in [secret, config, disguised] {
                let html = "<img src=\"\(url.absoluteString)\">"
                XCTAssertEqual(ImageEmbedder.clipboardHTML(html), Data(html.utf8), url.lastPathComponent)
            }
            // 没有扩展名但内容确实是图片，仍然内嵌
            let plain = try file("cover", png)
            XCTAssertEqual(ImageEmbedder.clipboardHTML("<img src=\"\(plain.absoluteString)\">"),
                           Data("<img src=\"data:image/png;base64,\(png.base64EncodedString())\">".utf8))
            let svg = try file("a.svg", Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8))
            XCTAssertTrue(String(decoding: ImageEmbedder.clipboardHTML("<img src=\"\(svg.absoluteString)\">"), as: UTF8.self)
                .contains("data:image/svg+xml;base64,"))
        }
    }

    func testPartialWriteLeavesExistingFileIntactAndRemovesTemporaryFile() throws {
        try inDirectory { directory in
            let url = directory.appendingPathComponent("keep.html")
            let original = Data("原文件".utf8)
            try original.write(to: url)
            XCTAssertThrowsError(try ImageEmbedder.writeAtomically(to: url) { file in
                try file.write(contentsOf: Data("半成品".utf8))
                throw CocoaError(.fileWriteOutOfSpace)
            })
            XCTAssertEqual(try Data(contentsOf: url), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["keep.html"])
        }
    }
}
