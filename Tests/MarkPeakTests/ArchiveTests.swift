import XCTest
@testable import MarkPeak

final class ArchiveTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("anypeak-archive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private func run(_ tool: String, _ arguments: [String], in directory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = directory ?? folder
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
    }

    private func source() throws -> URL {
        let root = file("src")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("资料/深层"), withIntermediateDirectories: true)
        try "第一行\n".write(to: root.appendingPathComponent("资料/深层/文本.txt"), atomically: true, encoding: .utf8)
        try "# 标题\n".write(to: root.appendingPathComponent("资料/说明.md"), atomically: true, encoding: .utf8)
        try Data(repeating: 65, count: 200_000).write(to: root.appendingPathComponent("a.bin"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("链接").path, withDestinationPath: "资料/说明.md")
        return root
    }

    /// 最小的 zip（只存储）：可以放任意字节的文件名和符号链接
    static func zip(_ items: [(name: Data, data: Data, mode: UInt32)]) -> Data {
        func number(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
        func crc(_ data: Data) -> Int {
            var value: UInt32 = 0xFFFF_FFFF
            for byte in data { value ^= UInt32(byte); for _ in 0..<8 { value = value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 } }
            return Int(~value)
        }
        var body = Data(), table = Data()
        for item in items {
            let common = number(20, 2) + number(0, 2) + number(0, 2) + number(0x7000, 2) + number(0x58A6, 2) + number(crc(item.data), 4) + number(item.data.count, 4) + number(item.data.count, 4) + number(item.name.count, 2) + number(0, 2)
            table += number(0x0201_4b50, 4) + number(3 << 8 | 20, 2) + common + number(0, 2) + number(0, 2) + number(0, 2) + number(Int(item.mode) << 16, 4) + number(body.count, 4) + item.name
            body += number(0x0403_4b50, 4) + common + item.name + item.data
        }
        return body + table + number(0x0605_4b50, 4) + number(0, 4) + number(items.count, 2) + number(items.count, 2) + number(table.count, 4) + number(body.count, 4) + number(0, 2)
    }
    private static func text(_ name: String, _ content: String = "x") -> (name: Data, data: Data, mode: UInt32) { (Data(name.utf8), Data(content.utf8), 0o100644) }
    private static func link(_ name: String, _ target: String) -> (name: Data, data: Data, mode: UInt32) { (Data(name.utf8), Data(target.utf8), 0o120777) }

    @discardableResult
    private func extractAll(_ url: URL, to name: String, password: String? = nil, limit: Int64 = .max) throws -> (URL, ArchiveReport) {
        let listing = try ArchiveReader.list(url), root = ArchiveNode.tree(listing.entries), target = file(name)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return (target, try ArchiveReader.extract(url, root.plan(root.children), listing: listing, into: target, password: password, limit: limit))
    }
    private func read(_ url: URL, _ path: String) -> String? { try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8) }

    func testRegressionEmptySparseTarEntryKeepsLogicalSize() throws {
        let original = file("holes.bin"), archive = file("holes.tar"), output = file("out")
        try Data().write(to: original)
        let handle = try FileHandle(forWritingTo: original)
        try handle.truncate(atOffset: 4 << 20)
        try handle.close()
        try run("/usr/bin/tar", ["--format", "pax", "-cf", archive.path, original.lastPathComponent])
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let listing = try ArchiveReader.list(archive)
        let report = try ArchiveReader.extract(archive, [0: ["restored"]], listing: listing, into: output, password: nil, limit: 8 << 20)
        XCTAssertEqual(report.written, 1)
        XCTAssertTrue(try Data(contentsOf: output.appendingPathComponent("restored")) == Data(contentsOf: original))
    }

    func testFormatsListAndExtract() throws {
        let root = try source()
        try run("/usr/bin/zip", ["-qry", "../a.zip", "."], in: root)
        for (name, flags) in [("a.7z", ["--format", "7zip"]), ("a.tar", []), ("a.tgz", ["-z"]), ("a.tar.bz2", ["-j"]), ("a.tar.xz", ["-J"])] {
            try run("/usr/bin/bsdtar", flags + ["-cf", "../" + name, "."], in: root)
        }
        for name in ["a.zip", "a.7z", "a.tar", "a.tgz", "a.tar.bz2", "a.tar.xz"] {
            let listing = try ArchiveReader.list(file(name)), tree = ArchiveNode.tree(listing.entries)
            XCTAssertNil(listing.problem, name)
            XCTAssertEqual(tree.count, 4, name)
            XCTAssertEqual(tree.children.first?.name, "资料", name) // 文件夹排在前面
            let text = try XCTUnwrap(tree.find(["资料", "深层", "文本.txt"]), name)
            XCTAssertEqual(text.size, 10, name)
            XCTAssertNotNil(text.entry?.modified, name)
            XCTAssertEqual(tree.target(of: try XCTUnwrap(tree.find(["链接"])))?.name, "说明.md", name)
            let (out, report) = try extractAll(file(name), to: "out-" + name)
            XCTAssertEqual(read(out, "资料/深层/文本.txt"), "第一行\n", name)
            XCTAssertEqual(read(out, "链接"), "# 标题\n", name)
            XCTAssertEqual(report.written, 4, name)
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("a.bin")).count, 200_000, name)
        }
        // zip 能给出每个文件压缩后的大小
        let big = ArchiveNode.tree(try ArchiveReader.list(file("a.zip")).entries).find(["a.bin"])
        XCTAssertLessThan(try XCTUnwrap(big?.packed), 2_000)
    }

    func testOnlyRequestedFileIsWritten() throws {
        let root = try source()
        try run("/usr/bin/bsdtar", ["-czf", "../a.tgz", "."], in: root)
        let listing = try ArchiveReader.list(file("a.tgz")), tree = ArchiveNode.tree(listing.entries), out = file("one")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let node = try XCTUnwrap(tree.find(["资料", "说明.md"]))
        _ = try ArchiveReader.extract(file("a.tgz"), tree.plan([node]), listing: listing, into: out, password: nil, limit: .max)
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: out.path), ["说明.md"])
    }

    func testSingleCompressedFile() throws {
        try "a,b\n1,2\n".write(to: file("报表.csv"), atomically: true, encoding: .utf8)
        try run("/usr/bin/gzip", ["-k", "报表.csv"])
        let listing = try ArchiveReader.list(file("报表.csv.gz"))
        XCTAssertEqual(listing.entries.map(\.path), [["报表.csv"]])
        XCTAssertEqual(listing.entries.first?.size, 8)
        XCTAssertEqual(read(try extractAll(file("报表.csv.gz"), to: "gz").0, "报表.csv"), "a,b\n1,2\n")
    }

    func testChineseNamesWithoutEncodingFlag() throws {
        let names = ["合同/甲方资料/合同正文.txt", "合同/报价单.csv"]
        try Self.zip(names.map { ($0.data(using: EditableTextDocument.chinese)!, Data("x".utf8), 0o100644) }).write(to: file("gbk.zip"))
        XCTAssertEqual(try ArchiveReader.list(file("gbk.zip")).entries.map { $0.path.joined(separator: "/") }, names)
        XCTAssertEqual(read(try extractAll(file("gbk.zip"), to: "gbk").0, names[0]), "x")
    }

    func testNothingEscapesTheFolder() throws {
        try Self.zip([Self.text("../../escape.txt"), Self.text("\(folder.path)/absolute.txt"), Self.text("ok/../../nested.txt"), Self.text("..\\windows.txt"),
                      Self.link("abs", "/tmp"), Self.link("up", ".."), Self.link("dot", "."), Self.link("chain", "dot/.."), Self.text("up/through.txt"), Self.text("chain/deep.txt"),
                      Self.text("good/a.txt", "good"), Self.link("good/inner", "a.txt")]).write(to: file("evil.zip"))
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        let (out, report) = try extractAll(file("evil.zip"), to: "box")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), before.union(["box"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("escape.txt").path))
        XCTAssertGreaterThan(report.links, 0)
        // 留下的每个文件和链接，实际位置都在目录里
        let root = String(cString: realpath(out.path, nil))
        for path in try FileManager.default.subpathsOfDirectory(atPath: out.path) {
            let real = try XCTUnwrap(realpath(out.appendingPathComponent(path).path, nil), path)
            XCTAssertTrue(String(cString: real).hasPrefix(root), path)
        }
        XCTAssertEqual(read(out, "good/inner"), "good")
        XCTAssertEqual(try ArchiveReader.list(file("evil.zip")).entries.filter(\.escapes).count, 4)
    }

    func testHardlinks() throws {
        let root = file("hard")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "same".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.linkItem(at: root.appendingPathComponent("a.txt"), to: root.appendingPathComponent("b.txt"))
        try run("/usr/bin/bsdtar", ["-cf", "../h.tar", "a.txt", "b.txt"], in: root)
        let listing = try ArchiveReader.list(file("h.tar")), tree = ArchiveNode.tree(listing.entries)
        let (out, _) = try extractAll(file("h.tar"), to: "both")
        XCTAssertEqual(read(out, "a.txt"), "same")
        XCTAssertEqual(read(out, "b.txt"), "same")
        // 只要第二个名字时，取的是第一个的内容
        let only = file("only")
        try FileManager.default.createDirectory(at: only, withIntermediateDirectories: true)
        _ = try ArchiveReader.extract(file("h.tar"), tree.plan([try XCTUnwrap(tree.find(["b.txt"]))]), listing: listing, into: only, password: nil, limit: .max)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: only.path), ["b.txt"])
        XCTAssertEqual(read(only, "b.txt"), "same")
    }

    func testPasswords() throws {
        let root = try source()
        try run("/usr/bin/zip", ["-qr", "-P", "fixture", "../old.zip", "a.bin", "资料"], in: root)
        try run("/usr/bin/bsdtar", ["--format", "zip", "--options", "zip:encryption=aes256", "--passphrase", "fixture", "-cf", "../aes.zip", "资料"], in: root)
        for name in ["old.zip", "aes.zip"] {
            XCTAssertTrue(try ArchiveReader.list(file(name)).isEncrypted, name)
            XCTAssertThrowsError(try extractAll(file(name), to: "none-" + name), name) { XCTAssertEqual($0 as? ArchiveError, .passwordRequired, name) }
            XCTAssertThrowsError(try extractAll(file(name), to: "bad-" + name, password: "nope"), name) { XCTAssertEqual($0 as? ArchiveError, .wrongPassword, name) }
            XCTAssertEqual(read(try extractAll(file(name), to: "good-" + name, password: "fixture").0, "资料/说明.md"), "# 标题\n", name)
        }
    }

    func testSizeLimitCountsRealBytes() throws {
        try Data(count: 5_000_000).write(to: file("zero.bin"))
        try run("/usr/bin/gzip", ["-k", "zero.bin"])
        XCTAssertThrowsError(try extractAll(file("zero.bin.gz"), to: "limited", limit: 1_000_000)) { XCTAssertEqual($0 as? ArchiveError, .tooLarge(1_000_000)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file("limited").path), [])
    }

    func testNotAnArchive() throws {
        try "just text".write(to: file("fake.zip"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ArchiveReader.list(file("fake.zip")))
        let root = try source()
        try run("/usr/bin/zip", ["-qr", "../cut.zip", "."], in: root)
        try Data(contentsOf: file("cut.zip")).prefix(300).write(to: file("cut.zip"))
        // 断掉的压缩包：能解的先解出来，并说明不完整
        XCTAssertNotNil(try ArchiveReader.list(file("cut.zip")).problem)
    }

    func testDuplicateNamesAndQuarantine() throws {
        try Self.zip([Self.text("A.txt", "1"), Self.text("a.txt", "2"), Self.text("x/same.txt", "3"), Self.text("y/same.txt", "4")]).write(to: file("dup.zip"))
        setxattr(file("dup.zip").path, "com.apple.quarantine", "0081;0;Test;", 12, 0, 0)
        let (out, _) = try extractAll(file("dup.zip"), to: "dup")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).count, 4)
        XCTAssertGreaterThan(getxattr(out.appendingPathComponent("A.txt").path, "com.apple.quarantine", nil, 0, 0, 0), 0)
        let listing = try ArchiveReader.list(file("dup.zip")), tree = ArchiveNode.tree(listing.entries)
        XCTAssertEqual(Set(tree.plan(tree.search("same")).values), [["same.txt"], ["same 2.txt"]])
        XCTAssertEqual(ArchiveReader.freeName("A.txt", in: out).lastPathComponent, "A 3.txt")
    }

    func testManyEntries() throws {
        try Self.zip((0..<50_000).map { Self.text("dir\($0 / 500)/file-\($0).txt", "") }).write(to: file("many.zip"))
        let start = Date(), listing = try ArchiveReader.list(file("many.zip")), read = Date(), tree = ArchiveNode.tree(listing.entries)
        XCTAssertEqual(tree.count, 50_000)
        print("五万项：读取 \(read.timeIntervalSince(start)) 建树 \(Date().timeIntervalSince(read))")
        XCTAssertLessThan(Date().timeIntervalSince(start), 8) // 调试构建
    }

    func testZipFileReadsByPath() throws {
        let root = try source()
        try run("/usr/bin/zip", ["-qr", "../a.zip", "."], in: root)
        let zip = try XCTUnwrap(ZipFile(file("a.zip")))
        let item = try XCTUnwrap(zip.items.first { String(decoding: $0.name, as: UTF8.self) == "a.bin" })
        XCTAssertEqual(zip.read(item), Data(repeating: 65, count: 200_000))
        XCTAssertNil(zip.read(item, limit: 1_000))
        XCTAssertNil(ZipFile(root.appendingPathComponent("a.bin")))
    }

    /// 手工拼一个用 AES 加密的 7z：能列出文件名，取内容时说明不支持
    func testEncrypted7zExplainsWhy() throws {
        func crc(_ data: Data) -> Data {
            var value: UInt32 = 0xFFFF_FFFF
            for byte in data { value ^= UInt32(byte); for _ in 0..<8 { value = value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 } }
            return withUnsafeBytes(of: (~value).littleEndian) { Data($0) }
        }
        let name = Data("密.txt".utf16.flatMap { [UInt8($0 & 255), UInt8($0 >> 8)] } + [0, 0])
        let header = Data([1, 4, 6, 0, 1, 9, 16, 0, 7, 11, 1, 0, 1, 0x24, 6, 0xF1, 7, 1, 2, 0, 0, 12, 16, 0, 8, 0, 0, 5, 1, 17, UInt8(name.count + 1), 0]) + name + Data([0, 0])
        let place = withUnsafeBytes(of: UInt64(16).littleEndian) { Data($0) } + withUnsafeBytes(of: UInt64(header.count).littleEndian) { Data($0) } + crc(header)
        try (Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4]) + crc(place) + place + Data(repeating: 9, count: 16) + header).write(to: file("locked.7z"))
        let listing = try ArchiveReader.list(file("locked.7z"))
        XCTAssertEqual(listing.entries.map(\.path), [["密.txt"]])
        XCTAssertTrue(listing.isEncrypted)
        XCTAssertFalse(listing.acceptsPassword)
        XCTAssertThrowsError(try extractAll(file("locked.7z"), to: "locked", password: "x")) { XCTAssertEqual($0 as? ArchiveError, .encryptionUnsupported) }
    }

    @MainActor func testSessionPreviewsAndCleansUp() async throws {
        let root = try source()
        try run("/usr/bin/zip", ["-qr", "-P", "fixture", "../a.zip", "."], in: root)
        var session: ArchiveSession? = ArchiveSession(url: file("a.zip"))
        func wait(_ check: () -> Bool) async { for _ in 0..<200 where !check() { try? await Task.sleep(for: .milliseconds(20)) } }
        await wait { session?.listing != nil }
        session!.select([try XCTUnwrap(session!.root.find(["资料", "说明.md"]))])
        guard case .password(false) = session!.preview else { return XCTFail("应当要密码") }
        await session!.unlock("fixture")
        var opened: URL?
        await wait { if case .file(let url) = session!.preview { opened = url }; return opened != nil }
        let preview = try XCTUnwrap(opened)
        XCTAssertEqual(preview.lastPathComponent, "说明.md")
        XCTAssertEqual(try String(contentsOf: preview, encoding: .utf8), "# 标题\n")
        let first = await session!.extract(session!.root.children, to: folder), second = await session!.extract(session!.root.children, to: folder)
        XCTAssertEqual((first + second).map(\.lastPathComponent), ["a", "a 2"])
        session = nil
        await wait { !FileManager.default.fileExists(atPath: preview.path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.path))
    }

    /// 异常退出留下的临时文件要清掉，还在运行的进程的不能动
    func testSweepKeepsRunningProcesses() throws {
        func start(_ tool: String, _ arguments: [String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            try process.run()
            return process
        }
        let gone = try start("/usr/bin/true", []), running = try start("/bin/sleep", ["60"])
        defer { running.terminate() }
        gone.waitUntilExit()
        let mark = UUID().uuidString, mine = ArchiveCache()
        let kept = ["\(running.processIdentifier)-\(mark)", "\(getpid())-\(mark)", "1-\(mark)"], removed = ["\(gone.processIdentifier)-\(mark)", "没有进程号\(mark)"]
        for name in kept + removed { try FileManager.default.createDirectory(at: ArchiveCache.base.appendingPathComponent(name + "/a"), withIntermediateDirectories: true) }
        defer { kept.forEach { try? FileManager.default.removeItem(at: ArchiveCache.base.appendingPathComponent($0)) } }
        let slot = try mine.slot()
        ArchiveCache.sweep()
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: ArchiveCache.base.path))
        XCTAssertTrue(left.isSuperset(of: kept))
        XCTAssertTrue(left.isDisjoint(with: removed))
        XCTAssertTrue(FileManager.default.fileExists(atPath: slot.path))
    }

    func testChangedArchiveIsRefused() throws {
        try Self.zip([Self.text("a.txt", "1"), Self.text("b.txt", "2")]).write(to: file("c.zip"))
        let listing = try ArchiveReader.list(file("c.zip")), out = file("changed")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Self.zip([Self.text("别的.txt", "3"), Self.text("b.txt", "2")]).write(to: file("c.zip"), options: .atomic)
        XCTAssertThrowsError(try ArchiveReader.extract(file("c.zip"), [0: ["a.txt"]], listing: listing, into: out, password: nil, limit: .max)) { XCTAssertEqual($0 as? ArchiveError, .missing) }
    }

    // MARK: 畸形和恶意的压缩包

    /// 只有目录的 zip：每个文件都声称有 size 这么大，用 zip64 字段写。directory 给定时，目录的大小和位置写在 zip64 结束记录里
    private func claims(_ size: UInt64, packed: UInt64 = 0, count: Int, directory: ((_ start: Int, _ length: Int, _ total: Int) -> (size: UInt64, start: UInt64))? = nil) -> Data {
        func pack(_ fields: [(UInt64, Int)]) -> Data { Data(fields.flatMap { value, count in (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) } }) }
        var body = Data(), table = Data()
        for index in 0..<count {
            let name = Data("\(index).bin".utf8), extra = pack([(1, 2), (16, 2), (size, 8), (packed, 8)])
            let common = pack([(45, 2), (0, 2), (0, 2), (0x58A6_7000, 4), (0, 4), (0xFFFF_FFFF, 4), (0xFFFF_FFFF, 4), (UInt64(name.count), 2), (20, 2)])
            table += pack([(0x0201_4b50, 4), (3 << 8 | 45, 2)]) + common + pack([(0, 6), (0o100644 << 16, 4), (UInt64(body.count), 4)]) + name + extra
            body += pack([(0x0403_4b50, 4)]) + common + name + extra
        }
        let (start, length, items) = (body.count, table.count, UInt64(count)), place = start + length
        guard let written = directory?(start, length, place + 98) else { return body + table + pack([(0x0605_4b50, 4), (0, 4), (items, 2), (items, 2), (UInt64(length), 4), (UInt64(start), 4), (0, 2)]) }
        let record = pack([(0x0606_4b50, 4), (44, 8), (45, 2), (45, 2), (0, 8), (items, 8), (items, 8), (written.size, 8), (written.start, 8)])
        let locator = pack([(0x0706_4b50, 4), (0, 4), (UInt64(place), 8), (1, 4)])
        return body + table + record + locator + pack([(0x0605_4b50, 4), (0, 4), (0xFFFF, 2), (0xFFFF, 2), (0xFFFF_FFFF, 4), (0xFFFF_FFFF, 4), (0, 2)])
    }

    @MainActor func testHugeClaimedSizesDoNotOverflow() async throws {
        try claims(UInt64(Int64.max), count: 3).write(to: file("huge.zip"))
        let listing = try ArchiveReader.list(file("huge.zip")), tree = ArchiveNode.tree(listing.entries)
        XCTAssertEqual(listing.entries.map(\.size), [.max, .max, .max])
        XCTAssertEqual(tree.size, .max)
        let session = ArchiveSession(url: file("huge.zip"))
        for _ in 0..<200 where session.listing == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(ArchiveNode.total(session.root.children), .max)
    }

    func testZipFileRejectsImpossibleDirectory() throws {
        for start in [UInt64(Int64.max), UInt64(Int64.max) - 100, 1 << 40, .max] {
            try claims(10, count: 1) { _, _, total in (UInt64(total), start) }.write(to: file("place.zip"))
            XCTAssertNil(ZipFile(file("place.zip")), "\(start)")
        }
        // 同样的写法，大小和位置正确时照常读出来
        try claims(10, count: 2) { start, length, _ in (UInt64(length), UInt64(start)) }.write(to: file("place.zip"))
        XCTAssertEqual(ZipFile(file("place.zip"))?.items.map(\.size), [10, 10])
    }

    /// 实况照片的视频可以超过 read 的上限
    func testLargeVideoStillExtracts() throws {
        let size = ZipReader.limit + (10 << 20)
        FileManager.default.createFile(atPath: file("a.mov").path, contents: nil)
        truncate(file("a.mov").path, off_t(size))
        for flag in ["-0", "-1"] {
            try? FileManager.default.removeItem(at: file("a.livp"))
            try run("/usr/bin/zip", ["-q", flag, "a.livp", "a.mov"])
            let zip = try XCTUnwrap(ZipReader(file("a.livp")))
            XCTAssertNil(zip.read("a.mov"))
            try zip.extract(zip.entries[0], to: file("out.mov"))
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file("out.mov").path)[.size] as? Int, size, flag)
        }
    }

    /// U 盘等不支持克隆的磁盘上，每个硬链接都要实际写一遍，总量不能超过上限；支持克隆的磁盘不占空间，不算
    func testHardlinkCopiesCountTowardsTheLimit() throws {
        let root = file("hard"), disk = file("disk")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: disk, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 1_000_000).write(to: root.appendingPathComponent("0"))
        for index in 1...8 { try FileManager.default.linkItem(at: root.appendingPathComponent("0"), to: root.appendingPathComponent("\(index)")) }
        try run("/usr/bin/bsdtar", ["-cf", "../many.tar"] + (0...8).map(String.init), in: root)
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-size", "24m", "-fs", "HFS+", "-volname", "anypeak-test", "disk.dmg"])
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-noautoopen", "-mountpoint", disk.path, "disk.dmg"])
        defer { try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", disk.path]) }
        XCTAssertThrowsError(try extractAll(file("many.tar"), to: "disk/limited", limit: 4_500_000)) { XCTAssertEqual($0 as? ArchiveError, .tooLarge(4_500_000)) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file("disk/limited").path).count, 4)
        let (out, report) = try extractAll(file("many.tar"), to: "disk/enough", limit: 9_000_000)
        XCTAssertEqual([Int64(report.written), Int64(report.links), report.bytes], [9, 0, 9_000_000])
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("8")), Data(repeating: 7, count: 1_000_000))
        guard try folder.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning == true else { return }
        let (cloned, free) = try extractAll(file("many.tar"), to: "cloned", limit: 1_000_000)
        XCTAssertEqual([Int64(free.written), Int64(free.links), free.bytes], [9, 0, 1_000_000])
        XCTAssertEqual(try Data(contentsOf: cloned.appendingPathComponent("8")).count, 1_000_000)
    }

    /// 解锁只为验证密码：最小的文件也很大时解到上限为止，仍能判断密码对错
    @MainActor func testUnlockDoesNotUnpackWithoutLimit() async throws {
        let size = Int(ArchiveSession.previewLimit) + (10 << 20)
        FileManager.default.createFile(atPath: file("zero.bin").path, contents: nil)
        truncate(file("zero.bin").path, off_t(size))
        try run("/usr/bin/zip", ["-q", "-1", "-P", "fixture", "big.zip", "zero.bin"])
        // 把写明的大小改成 0，界面上看不出它有多大
        var bytes = try Data(contentsOf: file("big.zip"))
        let table = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 1, 2]), options: .backwards)?.lowerBound)
        for at in [22, table + 24] { bytes.replaceSubrange(at..<(at + 4), with: Data(count: 4)) }
        try bytes.write(to: file("liar.zip"))
        for name in ["big.zip", "liar.zip"] {
            let session = ArchiveSession(url: file(name))
            func wait(_ check: () -> Bool) async { for _ in 0..<500 where !check() { try? await Task.sleep(for: .milliseconds(20)) } }
            await wait { session.listing != nil }
            session.select(session.root.children)
            guard case .password(false) = session.preview else { return XCTFail("应当要密码 " + name) }
            await session.unlock("wrong")
            guard case .password(true) = session.preview else { return XCTFail("密码不对时应当再问 " + name) }
            let watch = Task.detached { () -> Int in
                var most = 0
                while !Task.isCancelled {
                    let files = FileManager.default.enumerator(at: ArchiveCache.base, includingPropertiesForKeys: [.fileSizeKey])?.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } } ?? []
                    most = max(most, files.max() ?? 0)
                    try? await Task.sleep(for: .milliseconds(2))
                }
                return most
            }
            await session.unlock("fixture")
            watch.cancel()
            let most = await watch.value
            XCTAssertLessThanOrEqual(most, Int(ArchiveSession.previewLimit), name)
            // 密码记住了，文件比预览上限大，接着问要不要取
            await wait { if case .confirm = session.preview { true } else { false } }
            guard case .confirm = session.preview else { return XCTFail("密码正确后应当接着预览 " + name) }
        }
    }

    /// 声称有内容却没有压缩数据
    func testZipEntryWithoutData() throws {
        var bytes = Self.zip([Self.text("a.txt", ""), Self.text("b.txt", "好的")])
        let table = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 1, 2]))?.lowerBound)
        for (at, value) in [(8, 8), (22, 100), (table + 10, 8), (table + 24, 100)] { bytes[at] = UInt8(value) }
        try bytes.write(to: file("empty.zip"))
        let reader = try XCTUnwrap(ZipReader(file("empty.zip"))), zip = try XCTUnwrap(ZipFile(file("empty.zip")))
        XCTAssertEqual(reader.entries.map(\.size), [100, 6])
        XCTAssertNil(reader.read("a.txt"))
        XCTAssertNil(ZipReader(data: bytes)?.read("a.txt"))
        XCTAssertNil(zip.read(zip.items[0]))
        XCTAssertThrowsError(try reader.extract(reader.entries[0], to: file("a.txt")))
        // 声称解开后有 512 MB：不写盘
        bytes[table + 27] = 0x20
        let liar = try XCTUnwrap(ZipReader(data: bytes))
        XCTAssertThrowsError(try liar.extract(liar.entries[0], to: file("liar.txt")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("liar.txt").path))
        XCTAssertEqual(reader.read("b.txt"), Data("好的".utf8))
        XCTAssertEqual(zip.read(zip.items[1]), Data("好的".utf8))
    }

    func testSuspiciousSizes() {
        XCTAssertFalse(ArchiveSession.suspicious(total: 400 << 20, archive: 1 << 20))
        XCTAssertTrue(ArchiveSession.suspicious(total: 600 << 20, archive: 1 << 20))
        XCTAssertFalse(ArchiveSession.suspicious(total: 3 << 30, archive: 2 << 30))
        XCTAssertTrue(ArchiveSession.suspicious(total: 5 << 30, archive: 5 << 30))
    }
}
