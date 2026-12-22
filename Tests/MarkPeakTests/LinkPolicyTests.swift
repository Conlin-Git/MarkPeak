import Foundation
import XCTest
@testable import MarkPeak

final class LinkPolicyTests: XCTestCase {
    func testWebLinksOpenAndOtherSchemesAskFirst() throws {
        for link in ["https://example.com/a?b=1", "HTTP://example.com", "mailto:a@example.com"] {
            XCTAssertEqual(LinkPolicy.action(for: try XCTUnwrap(URL(string: link))), .open, link)
        }
        for link in ["shortcuts://run-shortcut?name=X", "vscode://file/tmp/a", "ssh://host", "x-apple.systempreferences:com.apple.preference",
                     "javascript:alert(1)", "data:text/html,hi", "ftp://example.com/a"] {
            XCTAssertEqual(LinkPolicy.action(for: try XCTUnwrap(URL(string: link))), .confirm, link)
        }
    }

    func testLocalFilesNeverRunFromAClick() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        func file(_ name: String, executable: Bool = false) throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            if executable { try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
            return url
        }
        func folder(_ name: String) throws -> URL {
            let url = directory.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        for name in ["说明.md", "b.markdown"] { XCTAssertEqual(LinkPolicy.action(for: try file(name)), .markdown, name) }
        for name in ["a.pdf", "b.txt", "c.png", "d.docx", "e.html", "f.zip", "g.csv"] {
            XCTAssertEqual(LinkPolicy.action(for: try file(name)), .open, name)
        }
        // 外接磁盘上的普通文档常带可执行权限，仍可正常打开
        XCTAssertEqual(LinkPolicy.action(for: try file("外接盘.pdf", executable: true)), .open)
        for name in ["install.command", "a.sh", "b.py", "c.tool", "d.scpt", "e.terminal", "f.jar", "g.pkg", "h.inetloc", "i.COMMAND"] {
            XCTAssertEqual(LinkPolicy.action(for: try file(name)), .reveal, name)
        }
        XCTAssertEqual(LinkPolicy.action(for: try file("run", executable: true)), .reveal)
        XCTAssertEqual(LinkPolicy.action(for: try file("数据.未知类型", executable: true)), .reveal)
        for name in ["Evil.app", "Quick.workflow", "Pane.prefPane"] { XCTAssertEqual(LinkPolicy.action(for: try folder(name)), .reveal, name) }
        XCTAssertEqual(LinkPolicy.action(for: try folder("资料")), .open)
        // 用文档扩展名的符号链接指向脚本
        let link = directory.appendingPathComponent("手册.pdf")
        try manager.createSymbolicLink(at: link, withDestinationURL: directory.appendingPathComponent("install.command"))
        XCTAssertEqual(LinkPolicy.action(for: link), .reveal)
        // 访达替身同样能指向脚本
        let alias = directory.appendingPathComponent("合同.pdf")
        let bookmark = try directory.appendingPathComponent("install.command").bookmarkData(options: .suitableForBookmarkFile)
        try URL.writeBookmarkData(bookmark, to: alias)
        XCTAssertEqual(LinkPolicy.action(for: alias), .reveal)
        XCTAssertEqual(LinkPolicy.action(for: directory.appendingPathComponent("没有.pdf")), .missing)
    }
}
