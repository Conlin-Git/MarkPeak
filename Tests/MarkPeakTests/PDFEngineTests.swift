import PDFKit
import XCTest
@testable import MarkPeak

@MainActor
final class PDFEngineTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pdf-engine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    // MARK: 素材

    /// 手写的 PDF：MediaBox 原点不在 0，CropBox 更小，每页旋转不同，带目录和页内链接。
    /// CoreGraphics 生成的文件会把原点归零，测不出偏移问题
    private func raw(rotates: [Int] = [0, 90, 180, 270], media: CGRect = CGRect(x: -100, y: 50, width: 600, height: 800), crop: CGRect = CGRect(x: -60, y: 120, width: 500, height: 660), text: Bool = true, upright: Bool = false) throws -> URL {
        func box(_ rect: CGRect) -> String { "[\(Int(rect.minX)) \(Int(rect.minY)) \(Int(rect.maxX)) \(Int(rect.maxY))]" }
        let count = rotates.count, last = 5 + count * 3
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R /Outlines 3 0 R >>",
            "<< /Type /Pages /Count \(count) /Kids [\((0..<count).map { "\(5 + $0 * 3) 0 R" }.joined(separator: " "))] /MediaBox \(box(media)) /Resources << /Font << /F1 4 0 R >> >> >>",
            "<< /Type /Outlines /First \(last) 0 R /Last \(last + count - 1) 0 R /Count \(count) >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        ]
        for (index, rotate) in rotates.enumerated() {
            let id = 5 + index * 3
            objects.append("<< /Type /Page /Parent 2 0 R /CropBox \(box(crop)) /Rotate \(rotate) /Contents \(id + 1) 0 R /Annots [\(id + 2) 0 R] >>")
            let x = Int(crop.minX), y = Int(crop.minY)
            // upright：文字随页面旋转反向书写，读者看到的是正的，横放的扫描件和表格常见
            let matrix = upright ? ["1 0 0 1", "0 1 -1 0", "-1 0 0 -1", "0 -1 1 0"][rotate / 90] : "1 0 0 1"
            let content = text ? "BT /F1 24 Tf \(matrix) \(x + (upright ? 250 : 60)) \(y + 300) Tm (Needle\(index) offset page) Tj ET 0 0 1 rg \(x) \(y) 10 10 re f" : "0 0 1 rg \(x) \(y) 10 10 re f"
            objects.append("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream")
            objects.append("<< /Type /Annot /Subtype /Link /Border [0 0 0] /Rect [\(x) \(y) \(x + 100) \(y + 50)] /Dest [\(5 + (index + 1) % count * 3) 0 R /XYZ 0 200 0] >>")
        }
        for index in 0..<count {
            objects.append("<< /Title (Chapter \(index)) /Parent 3 0 R /Dest [\(5 + index * 3) 0 R /XYZ 0 300 0]\(index > 0 ? " /Prev \(last + index - 1) 0 R" : "")\(index < count - 1 ? " /Next \(last + index + 1) 0 R" : "") >>")
        }
        var data = Data("%PDF-1.4\n".utf8), offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(data.count)
            data.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        let table = data.count
        data.append(Data(("xref\n0 \(objects.count + 1)\n0000000000 65535 f \n" + offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
            + "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(table)\n%%EOF\n").utf8))
        let url = folder.appendingPathComponent("raw-\(UUID().uuidString.prefix(6)).pdf")
        try data.write(to: url)
        return url
    }

    /// 左半红、右半绿，能看出方向
    private func signature() throws -> URL {
        let context = CGContext(data: nil, width: 200, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 80))
        context.setFillColor(CGColor(srgbRed: 0, green: 0.8, blue: 0, alpha: 1))
        context.fill(CGRect(x: 100, y: 0, width: 100, height: 80))
        let url = folder.appendingPathComponent("sign.png")
        try XCTUnwrap(SignatureImage.png(context.makeImage()!)).write(to: url)
        return url
    }

    private func opened(_ url: URL, password: String? = nil) async -> PDFSession {
        let session = PDFSession(url: url)
        await session.load()
        if let password { session.unlock(password) }
        for _ in 0..<200 where !session.scanned && session.stage == .ready { await Task.yield() }
        return session
    }

    /// 某种颜色在画面里的范围，比例坐标，左上为原点
    private func region(_ page: PDFPage, _ match: (Int, Int, Int) -> Bool) -> CGRect? {
        let box = page.bounds(for: .cropBox), turned = page.rotation % 180 != 0
        let width = Int(turned ? box.height : box.width), height = Int(turned ? box.width : box.height)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        page.draw(with: .cropBox, to: context)
        let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
        var result: CGRect?
        for y in 0..<height {
            for x in 0..<width {
                let at = (y * width + x) * 4
                if match(Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2])) {
                    let spot = CGRect(x: x, y: y, width: 1, height: 1)
                    result = result?.union(spot) ?? spot
                }
            }
        }
        return result.map { CGRect(x: $0.minX / CGFloat(width), y: $0.minY / CGFloat(height), width: $0.width / CGFloat(width), height: $0.height / CGFloat(height)) }
    }
    private let isRed = { (r: Int, g: Int, b: Int) in r > 200 && g < 90 && b < 90 }
    private let isGreen = { (r: Int, g: Int, b: Int) in g > 150 && r < 110 && b < 110 }

    private func assertClose(_ a: CGRect?, _ b: CGRect?, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let a, let b else { return XCTFail("\(message)：没有找到", file: file, line: line) }
        for (x, y) in [(a.minX, b.minX), (a.minY, b.minY), (a.maxX, b.maxX), (a.maxY, b.maxY)] { XCTAssertEqual(x, y, accuracy: 0.008, message, file: file, line: line) }
    }

    func testFolderPrintKeepsRotatedCropAndText() async throws {
        let url = try raw()
        let original = try XCTUnwrap(PDFDocument(url: url))
        let job = try await FolderPrint.prepare([url])
        let output = try XCTUnwrap(PDFDocument(data: XCTUnwrap(job.data)))
        XCTAssertEqual(output.pageCount, 4)
        let blue = { (r: Int, g: Int, b: Int) in r < 80 && g < 80 && b > 180 }
        for index in 0..<4 {
            let before = try XCTUnwrap(original.page(at: index)), after = try XCTUnwrap(output.page(at: index))
            let size = index % 2 == 0 ? CGSize(width: 500, height: 660) : CGSize(width: 660, height: 500)
            XCTAssertEqual(after.bounds(for: .cropBox).size, size)
            XCTAssertTrue(after.string?.contains("Needle\(index)") == true)
            assertClose(region(before, blue), region(after, blue), "打印第 \(index + 1) 页")
        }
    }

    // MARK: 签名与固化

    func testFlattenedSignatureKeepsPositionTextAndGeometry() async throws {
        let file = try raw(), sign = try signature()
        let session = await opened(file)
        let document = try XCTUnwrap(session.document)
        var before: [(CGRect?, CGRect?)] = []
        for index in 0..<4 {
            let page = document.page(at: index)!, crop = page.bounds(for: .cropBox)
            session.place(sign, on: page, at: CGPoint(x: crop.minX + 190, y: crop.minY + 450))
            before.append((region(page, isRed), region(page, isGreen)))
            // 对读者来说总是正的：红在左、绿在右，宽大于高
            let (red, green) = (try XCTUnwrap(before[index].0), try XCTUnwrap(before[index].1))
            XCTAssertLessThan(red.maxX, green.minX + 0.01, "第 \(index) 页方向")
            XCTAssertEqual(red.midY, green.midY, accuracy: 0.01)
        }
        XCTAssertEqual(session.stampCount, 4)
        XCTAssertTrue(session.hasUnsavedChanges)
        try await session.save(flattens: true)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(session.stampCount, 0)

        let saved = try XCTUnwrap(PDFDocument(url: file))
        XCTAssertEqual(saved.pageCount, 4)
        for index in 0..<4 {
            let page = saved.page(at: index)!
            XCTAssertEqual(page.annotations.compactMap(\.type), ["Link"], "签名不再是批注，链接还在")
            XCTAssertEqual(page.rotation, index * 90)
            XCTAssertEqual(page.bounds(for: .cropBox).size, CGSize(width: 500, height: 660))
            XCTAssertEqual(page.bounds(for: .mediaBox).size, CGSize(width: 600, height: 800))
            XCTAssertEqual(page.string?.contains("Needle\(index) offset page"), true)
            assertClose(region(page, isRed), before[index].0, "第 \(index) 页红")
            assertClose(region(page, isGreen), before[index].1, "第 \(index) 页绿")
            XCTAssertEqual(page.annotations[0].destination?.page.map(saved.index(for:)), (index + 1) % 4, "页内链接仍指向原来的页")
            XCTAssertEqual(saved.outlineRoot?.child(at: index)?.destination?.page.map(saved.index(for:)), index, "目录仍指向原来的页")
        }
        XCTAssertEqual(saved.findString("Needle2", withOptions: []).count, 1)
    }

    func testUnflattenedSignatureStaysMovableAfterReopening() async throws {
        let file = try raw(rotates: [0, 90]), sign = try signature()
        let session = await opened(file)
        for index in 0..<2 {
            let page = session.document!.page(at: index)!, crop = page.bounds(for: .cropBox)
            session.place(sign, on: page, at: CGPoint(x: crop.midX, y: crop.midY))
        }
        let shown = (0..<2).map { region(session.document!.page(at: $0)!, isRed) }
        try await session.save()

        let again = await opened(file)
        XCTAssertEqual(again.stampCount, 2)
        for index in 0..<2 {
            let page = again.document!.page(at: index)!
            assertClose(region(page, isRed), shown[index], "普通保存后的位置")
            let stamp = try XCTUnwrap(page.annotations.first(where: \.isStamp))
            again.move(stamp, from: stamp.bounds, to: PDFGeometry.moved(stamp.bounds, by: CGPoint(x: 50, y: 80), within: page.bounds(for: .cropBox)))
        }
        let moved = (0..<2).map { region(again.document!.page(at: $0)!, isRed) }
        XCTAssertNotEqual(moved[0], shown[0])
        // 反复保存，不会越存越多
        try await again.save()
        try await again.save(flattens: true)
        let final = try XCTUnwrap(PDFDocument(url: file))
        for index in 0..<2 { assertClose(region(final.page(at: index)!, isRed), moved[index], "重新打开、移动、固化") }
    }

    func testFlatteningKeepsOtherAnnotationsAndForms() async throws {
        let file = try raw(rotates: [0]), sign = try signature()
        let session = await opened(file)
        let page = session.document!.page(at: 0)!, crop = page.bounds(for: .cropBox)
        let field = PDFAnnotation(bounds: CGRect(x: crop.minX + 50, y: crop.minY + 100, width: 120, height: 24), forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "姓名"
        field.widgetStringValue = "张三"
        page.addAnnotation(field)
        session.mark(page.selection(for: NSRange(location: 0, length: 7))!, .highlight)
        session.addNote(at: CGPoint(x: crop.midX, y: crop.maxY - 60), on: page)
        session.setText("请核对金额", of: page.annotations.first(where: \.isNote)!)
        session.place(sign, on: page, at: CGPoint(x: crop.midX, y: crop.midY))
        try await session.save(flattens: true)
        let saved = PDFDocument(url: file)!.page(at: 0)!
        XCTAssertEqual(saved.annotations.filter { $0.type == "Popup" }.count, 1, "便签的弹出窗口不重复")
        let kinds = Set(saved.annotations.compactMap(\.type))
        XCTAssertTrue(kinds.isSuperset(of: ["Link", "Widget", "Highlight", "Text"]), "\(kinds)")
        XCTAssertFalse(kinds.contains("Stamp"))
        XCTAssertEqual(saved.annotations.first(where: \.isNote)?.contents, "请核对金额")
        XCTAssertEqual(saved.annotations.first { $0.type == "Widget" }?.widgetStringValue, "张三")
    }

    /// 合同里原有的图章不是我们放的，固化签名时原样留着，还是能移动的批注
    func testFlatteningLeavesStampsFromOtherAppsAlone() async throws {
        let context = CGContext(data: nil, width: 60, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        let seal = folder.appendingPathComponent("seal.png")
        try XCTUnwrap(SignatureImage.png(context.makeImage()!)).write(to: seal)
        let isPurple = { (r: Int, g: Int, b: Int) in r > 200 && g < 90 && b > 200 }

        let draft = PDFDocument(url: try raw())!, file = folder.appendingPathComponent("合同.pdf")
        for index in 0..<4 {
            let page = draft.page(at: index)!, crop = page.bounds(for: .cropBox), stamp = SignatureStamp.make(seal, turn: page.rotation)!
            stamp.contents = index == 0 ? "公司公章" : nil
            stamp.bounds = CGRect(x: crop.minX + 300, y: crop.minY + 80, width: 90, height: 90)
            page.addAnnotation(stamp)
        }
        XCTAssertTrue(draft.write(to: file))

        let session = await opened(file)
        XCTAssertEqual(session.stampCount, 0, "原有的图章不算，不提示固化")
        for index in [0, 1, 2] {
            let page = session.document!.page(at: index)!, crop = page.bounds(for: .cropBox)
            session.place(try signature(), on: page, at: CGPoint(x: crop.minX + 190, y: crop.minY + 450))
        }
        // 以前放的、存盘时没有固化的签名，重新打开后照样认得
        try await session.save()
        let again = await opened(file)
        XCTAssertEqual(again.stampCount, 3)
        let shown = (0..<4).map { (region(again.document!.page(at: $0)!, isRed), region(again.document!.page(at: $0)!, isPurple)) }
        try await again.save(flattens: true)
        XCTAssertEqual(again.stampCount, 0)
        let saved = try XCTUnwrap(PDFDocument(url: file))
        for index in 0..<4 {
            let page = saved.page(at: index)!, stamps = page.annotations.filter(\.isStamp)
            XCTAssertEqual(stamps.count, 1, "第 \(index + 1) 页只剩原有的图章")
            XCTAssertEqual(stamps.first?.contents ?? "", index == 0 ? "公司公章" : "")
            assertClose(region(page, isPurple), shown[index].1, "第 \(index + 1) 页图章")
            if index < 3 { assertClose(region(page, isRed), shown[index].0, "第 \(index + 1) 页签名") }
            page.removeAnnotation(stamps[0])
            XCTAssertNil(region(page, isPurple), "图章没有画进页面")
            XCTAssertEqual(region(page, isRed) != nil, index < 3, "签名画进了页面")
        }
    }

    // MARK: 批注

    func testMarkupFollowsTextOnRotatedPages() async throws {
        for upright in [true, false] {
            let file = try raw(upright: upright), session = await opened(file)
            var shown: [CGRect] = []
            for index in 0..<4 {
                let page = session.document!.page(at: index)!, selection = page.selection(for: NSRange(location: 0, length: 7))!
                let text = selection.bounds(for: page), crop = page.bounds(for: .cropBox)
                XCTAssertTrue(session.mark(selection, .underline))
                let line = try XCTUnwrap(region(page, isRed), "第 \(index) 页没有下划线")
                shown.append(line)
                let sideways = !upright && index % 2 == 1
                XCTAssertLessThan(sideways ? line.width : line.height, 0.012, "第 \(index) 页下划线方向")
                XCTAssertGreaterThan(sideways ? line.height : line.width, 0.1)
                if upright {
                    // 在读者看到的文字下半部，不是盖在上面或侧面
                    let bottom: CGFloat = [1 - (text.minY - crop.minY) / crop.height, (text.maxX - crop.minX) / crop.width, (text.maxY - crop.minY) / crop.height, 1 - (text.minX - crop.minX) / crop.width][index]
                    XCTAssertEqual(line.midY, bottom, accuracy: 0.012, "第 \(index) 页贴着底边")
                }
            }
            try await session.save()
            let saved = PDFDocument(url: file)!
            for index in 0..<4 { assertClose(region(saved.page(at: index)!, isRed), shown[index], "保存后的下划线") }
        }
    }

    func testAnnotationsRoundTripAndUndo() async throws {
        let file = try raw(rotates: [0, 0])
        let session = await opened(file)
        let page = session.document!.page(at: 0)!
        let selection = page.selection(for: NSRange(location: 0, length: 7))!
        for markup in [PDFMarkup.highlight, .underline, .strikeOut] { session.mark(selection, markup) }
        XCTAssertEqual(page.annotations.count, 4)
        session.undo()
        session.undo()
        XCTAssertEqual(page.annotations.compactMap(\.type), ["Link", "Highlight"])
        session.redo()
        XCTAssertEqual(page.annotations.count, 3)
        try await session.save()
        XCTAssertFalse(session.hasUnsavedChanges)
        // 保存后撤销仍可用，并重新标记为已修改
        session.undo()
        XCTAssertTrue(session.hasUnsavedChanges)
        session.redo()
        XCTAssertFalse(session.hasUnsavedChanges)

        let again = await opened(file)
        let saved = again.document!.page(at: 0)!
        XCTAssertEqual(saved.annotations.compactMap(\.type), ["Link", "Highlight", "Underline"])
        again.setColor(PDFMarkup.colors[1], of: saved.annotations[1])
        again.remove(saved.annotations[2])
        XCTAssertEqual(saved.annotations.count, 2)
        again.undo()
        again.undo()
        XCTAssertEqual(saved.annotations.count, 3)
        XCTAssertFalse(again.hasUnsavedChanges)
    }

    func testNoteIsKeptInsidePageAndEditIsOneStep() async throws {
        let session = await opened(try raw(rotates: [0]))
        let page = session.document!.page(at: 0)!, crop = page.bounds(for: .cropBox)
        session.addNote(at: CGPoint(x: crop.maxX - 1, y: crop.minY + 1), on: page)
        let note = try XCTUnwrap(page.annotations.first(where: \.isNote))
        XCTAssertTrue(crop.contains(note.bounds))
        session.setText("第一条", of: note)
        session.setText("第一条", of: note)
        XCTAssertEqual(note.contents, "第一条")
        session.undo()
        XCTAssertEqual(note.contents, "")
        session.undo()
        XCTAssertFalse(page.annotations.contains(where: \.isNote))
        XCTAssertFalse(session.hasUnsavedChanges)
    }

    // MARK: 页面

    private func titles(_ document: PDFDocument) -> [Int] {
        (0..<document.pageCount).map { Int(String(document.page(at: $0)!.string!.dropFirst(6).prefix(1)))! }
    }

    func testPageOperationsUndoAndSave() async throws {
        let file = try raw(rotates: [0, 0, 0, 0, 0]), other = try raw(rotates: [90, 0])
        let session = await opened(file)
        let document = session.document!
        func pages(_ indexes: [Int]) -> [PDFPage] { indexes.map { document.page(at: $0)! } }
        session.move(pages([3, 4]), to: 0)
        XCTAssertEqual(titles(document), [3, 4, 0, 1, 2])
        session.move(pages([0]), to: 5)
        XCTAssertEqual(titles(document), [4, 0, 1, 2, 3])
        session.delete(pages([1, 3]))
        XCTAssertEqual(titles(document), [4, 1, 3])
        session.rotate(pages([1]), by: 90)
        session.merge([other], at: 1)
        XCTAssertEqual(titles(document), [4, 0, 1, 1, 3])
        XCTAssertEqual((0..<5).map { document.page(at: $0)!.rotation }, [0, 90, 0, 90, 0])
        for _ in 0..<5 { session.undo() }
        XCTAssertEqual(titles(document), [0, 1, 2, 3, 4])
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual((0..<5).map { document.outlineRoot!.child(at: $0)!.destination?.page.map(document.index(for:)) }, [0, 1, 2, 3, 4], "撤销删页后目录恢复")
        for _ in 0..<5 { session.redo() }
        try await session.save()

        let saved = PDFDocument(url: file)!
        XCTAssertEqual(titles(saved), [4, 0, 1, 1, 3])
        XCTAssertEqual((0..<5).map { saved.page(at: $0)!.rotation }, [0, 90, 0, 90, 0])
        let targets = (0..<5).map { index -> Int? in saved.outlineRoot?.child(at: index)?.destination?.page.map(saved.index(for:)) }
        XCTAssertEqual(targets, [nil, 3, nil, 4, 0], "目录跟着页面走，删掉的页不再跳转")
        // 打开后马上挪页，页内链接也不能丢
        let quick = PDFSession(url: try raw())
        await quick.load()
        XCTAssertFalse(quick.scanned)
        quick.move([quick.document!.page(at: 3)!], to: 0)
        XCTAssertEqual((0..<4).map { index in quick.document!.page(at: index)!.annotations.compactMap { $0.jump?.page.map(quick.document!.index(for:)) } }, [[1], [2], [3], [0]])
        // 依次是原第 4 页、并入的 0 和 1、原第 1 页、原第 3 页。原来的 4→0、1→2 指向已删除的页，链接去掉
        let links = (0..<5).map { index in saved.page(at: index)!.annotations.compactMap { $0.jump?.page.map(saved.index(for:)) } }
        XCTAssertEqual(links, [[], [2], [1], [], [0]])
    }

    func testCannotDeleteEveryPage() async throws {
        let session = await opened(try raw(rotates: [0, 0]))
        session.delete((0..<2).map { session.document!.page(at: $0)! })
        XCTAssertEqual(session.document?.pageCount, 2)
        XCTAssertFalse(session.hasUnsavedChanges)
        // 同一页重复给几次，或者混进已经不在文档里的页，都只删真正选中的
        let page = session.document!.page(at: 0)!, stray = PDFDocument(url: try raw())!.page(at: 0)!
        session.delete([stray])
        XCTAssertFalse(session.hasUnsavedChanges)
        session.delete([page, page, stray])
        XCTAssertEqual(titles(session.document!), [1])
        session.undo()
        XCTAssertEqual(titles(session.document!), [0, 1])
    }

    /// 选文件的面板开着时页数可能变少，原来算好的位置会越界
    func testInsertPositionIsClamped() async throws {
        let session = await opened(try raw(rotates: [0, 0, 0])), document = session.document!, other = try raw(rotates: [0])
        session.merge([other], at: 9)
        XCTAssertEqual(titles(document), [0, 1, 2, 0])
        session.undo()
        session.merge([other], at: -3)
        XCTAssertEqual(titles(document), [0, 0, 1, 2])
        session.undo()
        session.move([document.page(at: 0)!], to: 99)
        XCTAssertEqual(titles(document), [1, 2, 0])
        session.move([document.page(at: 2)!, PDFPage()], to: -1)
        XCTAssertEqual(titles(document), [0, 1, 2])
        while session.hasUnsavedChanges { session.undo() }
        XCTAssertEqual(titles(document), [0, 1, 2])
    }

    /// 插入一页的代价随文件变大，千页文件里把第一页拖到最后，逐页重排会卡几十秒
    func testMovingPagesInsertsAsFewAsPossible() async throws {
        let method = try XCTUnwrap(class_getInstanceMethod(PDFDocument.self, #selector(PDFDocument.insert(_:at:))))
        typealias Original = @convention(c) (PDFDocument, Selector, PDFPage, Int) -> Void
        let original = method_getImplementation(method), call = unsafeBitCast(original, to: Original.self)
        var inserted = 0
        let spy: @convention(block) (PDFDocument, PDFPage, Int) -> Void = { document, page, index in
            inserted += 1
            call(document, #selector(PDFDocument.insert(_:at:)), page, index)
        }
        let session = await opened(try raw(rotates: Array(repeating: 0, count: 40))), document = session.document!
        method_setImplementation(method, imp_implementationWithBlock(spy))
        defer { method_setImplementation(method, original) }
        let pages = (0..<40).map { document.page(at: $0)! }
        for (moved, index, expected) in [([0], 40, 1), ([39], 0, 1), (Array(0..<30), 31, 1), (Array(10..<40), 9, 1), ([3, 20], 10, 2), (Array(0..<15) + [39], 16, 2), (Array(0..<10) + [30], 11, 2)] {
            inserted = 0
            session.move(moved.map { pages[$0] }, to: index)
            XCTAssertEqual(inserted, expected, "\(moved.count) 页移到 \(index)")
            session.undo()
            XCTAssertEqual(inserted, expected * 2, "撤销也一样")
            XCTAssertTrue((0..<40).allSatisfy { document.page(at: $0) === pages[$0] })
        }
    }

    /// 随机移动、删除、插入、签名、撤销和重做，页序、签名数和链接去处每一步都和按数组推算的一致
    func testRandomPageOperationsMatchModel() async throws {
        let file = try raw(rotates: Array(repeating: 0, count: 12)), other = try raw(rotates: [90, 0]), sign = try signature()
        let session = await opened(file), document = session.document!
        var random = Seeded(state: 20261223), states = [(0..<12).map { document.page(at: $0)! }], at = 0
        func pick(_ limit: Int) -> [PDFPage] { (0..<Int.random(in: 1...limit, using: &random)).map { _ in states[at].randomElement(using: &random)! } }
        for step in 0..<400 {
            let now = states[at]
            var next: [PDFPage]?
            switch Int.random(in: 0..<10, using: &random) {
            case 0...3:
                let pages = Set(pick(6).map(ObjectIdentifier.init)), index = Int.random(in: 0...now.count, using: &random), isPicked = { (page: PDFPage) in pages.contains(ObjectIdentifier(page)) }
                next = now[..<index].filter { !isPicked($0) } + now.filter(isPicked) + now[index...].filter { !isPicked($0) }
                if zip(now, next!).allSatisfy({ $0 === $1 }) { next = nil }
                session.move(now.filter(isPicked), to: index)
            case 4 where now.count > 6:
                let pages = pick(3)
                next = now.filter { page in !pages.contains { $0 === page } }
                session.delete(pages)
            case 5 where now.count < 20:
                let index = Int.random(in: 0...now.count, using: &random)
                session.merge([other], at: index)
                next = now[..<index] + [document.page(at: index)!, document.page(at: index + 1)!] + now[index...]
            case 6:
                session.place(sign, on: pick(1)[0], at: CGPoint(x: 100, y: 400))
                next = now
            case 7, 8: if at > 0 { at -= 1 }; session.undo()
            default: if at < states.count - 1 { at += 1 }; session.redo()
            }
            if let next {
                states.removeSubrange((at + 1)...)
                states.append(next)
                at += 1
            }
            guard document.pageCount == states[at].count, zip(0..., states[at]).allSatisfy({ document.page(at: $0) === $1 }) else { return XCTFail("第 \(step) 步页序不对") }
            XCTAssertEqual(session.stampCount, states[at].reduce(0) { $0 + $1.annotations.filter(\.isSignature).count }, "第 \(step) 步签名数")
        }
        XCTAssertGreaterThan(states.count, 30)
        let shown = titles(document), links = (0..<document.pageCount).map { index in document.page(at: index)!.annotations.compactMap { $0.jump?.page.map(document.index(for:)) } }
        try await session.save()
        let saved = PDFDocument(url: file)!
        XCTAssertEqual(titles(saved), shown)
        XCTAssertEqual((0..<saved.pageCount).map { index in saved.page(at: index)!.annotations.compactMap { $0.jump?.page.map(saved.index(for:)) } }, links)
    }
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }
    }

    func testExportSelectedPages() async throws {
        let session = await opened(try raw())
        session.mark(session.document!.page(at: 2)!.selection(for: NSRange(location: 0, length: 7))!, .highlight)
        let target = folder.appendingPathComponent("部分.pdf")
        try PDFFiles.export([1, 2].map { session.document!.page(at: $0)! }, to: target)
        let saved = try XCTUnwrap(PDFDocument(url: target))
        XCTAssertEqual(titles(saved), [1, 2])
        XCTAssertEqual(saved.page(at: 0)?.rotation, 90)
        XCTAssertTrue(saved.page(at: 1)!.annotations.contains { $0.type == "Highlight" })
        XCTAssertEqual(session.document?.pageCount, 4)
        XCTAssertEqual((0..<2).map { index in saved.page(at: index)!.annotations.compactMap { $0.jump?.page.map(saved.index(for:)) } }, [[1], []], "去处没有导出的链接去掉")
    }

    // MARK: 加密

    private func locked(_ options: [PDFDocumentWriteOption: Any]) throws -> URL {
        let url = folder.appendingPathComponent("locked-\(UUID().uuidString.prefix(4)).pdf")
        XCTAssertTrue(PDFDocument(url: try raw())!.write(to: url, withOptions: options))
        return url
    }

    func testEncryptedFileKeepsPasswordUntilRemoved() async throws {
        let file = try locked([.userPasswordOption: "open", .ownerPasswordOption: "own"]), sign = try signature()
        let session = await opened(file)
        guard case .locked = session.stage else { return XCTFail("应当先要密码") }
        XCTAssertEqual(session.capabilities, [])
        XCTAssertFalse(session.unlock("wrong"))
        XCTAssertTrue(session.unlock("open"))
        XCTAssertTrue(session.canEdit)
        let page = session.document!.page(at: 0)!
        session.place(sign, on: page, at: CGPoint(x: page.bounds(for: .cropBox).midX, y: page.bounds(for: .cropBox).midY))
        try await session.save(flattens: true)
        guard case .ready = session.stage else { return XCTFail("保存后不应再问密码") }
        let saved = PDFDocument(url: file)!
        XCTAssertTrue(saved.isLocked, "仍然加密")
        XCTAssertTrue(saved.unlock(withPassword: "open"))
        XCTAssertNotNil(region(saved.page(at: 0)!, isRed))
        XCTAssertTrue(PDFDocument(url: file)!.unlock(withPassword: "own"), "权限密码也没变")

        let plain = folder.appendingPathComponent("无密码.pdf")
        try await session.write(to: plain, removesPassword: true)
        let free = PDFDocument(url: plain)!
        XCTAssertFalse(free.isEncrypted)
        XCTAssertEqual(free.page(at: 3)?.string?.contains("Needle3"), true)
        XCTAssertEqual((0..<4).map { free.outlineRoot?.child(at: $0)?.destination?.page.map(free.index(for:)) }, [0, 1, 2, 3])
        XCTAssertEqual((0..<4).map { free.page(at: $0)?.annotations.first { $0.type == "Link" }?.destination?.page.map(free.index(for:)) }, [1, 2, 3, 0])
    }

    func testRestrictedFileIsReadOnlyUntilOwnerPassword() async throws {
        let file = try locked([.ownerPasswordOption: "own", .accessPermissionsOption: NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue)])
        let session = await opened(file)
        XCTAssertTrue(session.isRestricted)
        XCTAssertFalse(session.canEdit)
        let page = session.document!.page(at: 0)!
        session.rotate([page], by: 90)
        session.addNote(at: .zero, on: page)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertFalse(session.unlockEditing("nope"))
        XCTAssertTrue(session.unlockEditing("own"))
        XCTAssertTrue(session.canEdit)
    }

    /// 只设了权限密码的文件不输密码也能打开。解除限制后，固化要真的生效，重新读取后也不能退回只读
    func testOwnerPasswordSurvivesFlattenAndDiscard() async throws {
        let few = NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue), sign = try signature()
        for user in [nil, "open"] {
            var options: [PDFDocumentWriteOption: Any] = [.ownerPasswordOption: "own", .accessPermissionsOption: few]
            options[.userPasswordOption] = user
            let file = try locked(options), session = await opened(file, password: user)
            XCTAssertTrue(session.isRestricted)
            XCTAssertTrue(session.unlockEditing("own"))
            for index in 0..<4 {
                let page = session.document!.page(at: index)!, crop = page.bounds(for: .cropBox)
                session.place(sign, on: page, at: CGPoint(x: crop.midX, y: crop.midY))
            }
            let shown = (0..<4).map { region(session.document!.page(at: $0)!, isRed) }
            try await session.save(flattens: true)
            XCTAssertTrue(session.canEdit, "固化后仍可编辑")
            session.rotate([session.document!.page(at: 0)!], by: 90)
            session.discardChanges()
            for _ in 0..<100 where session.document?.page(at: 0)?.rotation != 0 { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(session.document?.page(at: 0)?.rotation, 0)
            XCTAssertTrue(session.canEdit, "放弃修改后仍可编辑")
            let plain = folder.appendingPathComponent("无密码-\(user ?? "").pdf")
            try await session.write(to: plain, removesPassword: true)
            XCTAssertEqual(PDFDocument(url: plain)?.isEncrypted, false)

            // 别人打开时限制还在，签名已经画进页面
            let saved = try XCTUnwrap(PDFDocument(url: file))
            XCTAssertEqual(saved.isLocked, user != nil)
            if let user { saved.unlock(withPassword: user) }
            XCTAssertNotEqual(saved.permissionsStatus, .owner)
            XCTAssertFalse(saved.allowsDocumentChanges)
            for index in 0..<4 {
                XCTAssertEqual(saved.page(at: index)?.annotations.compactMap(\.type), ["Link"], "第 \(index + 1) 页签名不再是批注")
                XCTAssertEqual(saved.page(at: index)?.rotation, index * 90)
                assertClose(region(saved.page(at: index)!, isRed), shown[index], "第 \(index + 1) 页签名位置")
            }
        }
    }

    /// 没有输过权限密码的，重新读取后限制照旧；打开密码就是权限密码的，一直可以编辑
    func testReloadDoesNotLiftRestrictions() async throws {
        let few = NSNumber(value: PDFAccessPermissions.allowsLowQualityPrinting.rawValue)
        let cases: [(options: [PDFDocumentWriteOption: Any], password: String?, edits: Bool)] = [
            ([:], nil, true),
            ([.userPasswordOption: "open", .ownerPasswordOption: "open"], "open", true),
            ([.ownerPasswordOption: "own", .accessPermissionsOption: few], nil, false),
            ([.userPasswordOption: "open", .ownerPasswordOption: "own", .accessPermissionsOption: few], "open", false),
        ]
        for (index, item) in cases.enumerated() {
            let session = await opened(try locked(item.options), password: item.password)
            XCTAssertEqual(session.canEdit, item.edits, "第 \(index) 种")
            if !item.edits { XCTAssertFalse(session.unlockEditing("nope")) }
            await session.load()
            guard case .ready = session.stage else { XCTFail("第 \(index) 种不应再问密码"); continue }
            XCTAssertEqual(session.canEdit, item.edits, "重新读取后，第 \(index) 种")
        }
    }

    // MARK: 保存

    /// 后台写盘时窗口还在读同一份文档，这期间后台不能改动它的批注
    func testSavingNeverChangesLiveAnnotationsInBackground() async throws {
        let name = NSSelectorFromString("_setVarious:forAnnotationKey:")
        guard let method = class_getInstanceMethod(PDFAnnotation.self, name) else { throw XCTSkip("这个系统版本的 PDFKit 没有这个方法") }
        typealias Original = @convention(c) (PDFAnnotation, Selector, AnyObject?, AnyObject) -> Bool
        let original = method_getImplementation(method), call = unsafeBitCast(original, to: Original.self), log = ChangeLog()
        let spy: @convention(block) (PDFAnnotation, AnyObject?, AnyObject) -> Bool = { annotation, value, key in
            if !Thread.isMainThread { log.add(annotation.page?.document, "\(annotation.type ?? "") \(key)") }
            return call(annotation, name, value, key)
        }
        method_setImplementation(method, imp_implementationWithBlock(spy))
        defer { method_setImplementation(method, original) }

        // 刚打开、链接还没读完就保存
        let quick = PDFSession(url: try raw())
        await quick.load()
        XCTAssertFalse(quick.scanned)
        quick.rotate([quick.document!.page(at: 0)!], by: 90)
        var ready: Bool?
        let watch = quick.$isBusy.dropFirst().sink { if $0 { ready = quick.scanned } }
        try await quick.save()
        watch.cancel()
        XCTAssertEqual(ready, true, "写盘前要先读完链接")
        XCTAssertEqual(log.changes(in: quick.document), [])
        let links = PDFDocument(url: quick.fileURL!)!
        XCTAssertEqual((0..<4).map { links.page(at: $0)!.annotations.first?.jump?.page.map(links.index(for:)) }, [1, 2, 3, 0])

        // 带勾选框的表单
        let draft = PDFDocument(url: try raw(rotates: [0, 0]))!, form = folder.appendingPathComponent("form.pdf")
        for index in 0..<2 {
            let box = PDFAnnotation(bounds: CGRect(x: 0, y: 200, width: 30, height: 30), forType: .widget, withProperties: nil)
            box.widgetFieldType = .button
            box.widgetControlType = .checkBoxControl
            box.fieldName = "同意\(index)"
            box.buttonWidgetStateString = "Yes"
            box.buttonWidgetState = index == 0 ? .onState : .offState
            draft.page(at: index)!.addAnnotation(box)
        }
        XCTAssertTrue(draft.write(to: form))
        let session = await opened(form)
        session.merge([try raw()], at: 2)
        session.addNote(at: CGPoint(x: 100, y: 300), on: session.document!.page(at: 1)!)
        for flattens in [false, true] {
            let document = session.document
            if flattens { session.place(try signature(), on: document!.page(at: 0)!, at: CGPoint(x: 200, y: 500)) }
            try await session.save(flattens: flattens)
            XCTAssertEqual(log.changes(in: document), [])
            let saved = try XCTUnwrap(PDFDocument(url: form))
            XCTAssertEqual(saved.pageCount, 6)
            XCTAssertEqual((0..<2).map { index in saved.page(at: index)!.annotations.first { $0.type == "Widget" }?.buttonWidgetState }, [.onState, .offState], "勾选状态不变")
            XCTAssertTrue(saved.page(at: 1)!.annotations.contains(where: \.isNote))
        }
    }
    private final class ChangeLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(PDFDocument?, String)] = []
        func add(_ document: PDFDocument?, _ text: String) { lock.withLock { items.append((document, text)) } }
        func changes(in document: PDFDocument?) -> [String] { lock.withLock { items.filter { $0.0 === document }.map(\.1) } }
    }

    /// 正拖着签名时按 ⌘S：保存开始时停在哪里就存哪里，不能丢了位置还标成已保存
    func testDraggingSignatureAcrossSave() async throws {
        let file = try raw(rotates: Array(repeating: 0, count: 400), media: CGRect(x: 0, y: 0, width: 600, height: 800), crop: CGRect(x: 0, y: 0, width: 600, height: 800)), session = await opened(file)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 900), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let canvas = PDFCanvasView(session)
        session.canvas = canvas
        window.contentView = canvas
        canvas.show(session.document, layout: .continuous, night: false)
        canvas.layoutSubtreeIfNeeded()
        let page = session.document!.page(at: 0)!, crop = page.bounds(for: .cropBox)
        let stamp = try XCTUnwrap(session.place(try signature(), on: page, at: CGPoint(x: crop.midX, y: crop.midY)))
        let overlay = try XCTUnwrap(canvas.subviews.compactMap { $0 as? PDFOverlay }.first), start = stamp.bounds
        func event(_ type: NSEvent.EventType, _ offset: CGFloat) -> NSEvent {
            let place = canvas.pdf.convert(canvas.pdf.convert(CGPoint(x: start.midX + offset, y: start.midY), from: page), to: nil)
            return NSEvent.mouseEvent(with: type, location: place, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        overlay.mouseDown(with: event(.leftMouseDown, 0))
        overlay.mouseDragged(with: event(.leftMouseDragged, 30))
        XCTAssertEqual(stamp.bounds.minX, start.minX + 30, accuracy: 0.5)
        let saving = Task { try await session.save() }
        while !session.isBusy { await Task.yield() }
        try await Task.sleep(for: .milliseconds(25))
        overlay.mouseDragged(with: event(.leftMouseDragged, 90))
        overlay.mouseUp(with: event(.leftMouseUp, 90))
        try await saving.value
        let saved = try XCTUnwrap(PDFDocument(url: file)?.page(at: 0)?.annotations.first(where: \.isStamp))
        XCTAssertTrue(session.hasUnsavedChanges || abs(saved.bounds.minX - stamp.bounds.minX) < 1, "文件里在 \(saved.bounds.minX)，窗口里在 \(stamp.bounds.minX)，却标成已保存")
        XCTAssertEqual(saved.bounds.minX, start.minX + 30, accuracy: 1)
        session.undo()
        XCTAssertEqual(stamp.bounds.minX, start.minX, accuracy: 0.5, "这次拖动可以撤销")
        XCTAssertTrue(session.hasUnsavedChanges)
    }

    func testPendingChangesAndDiscard() async throws {
        let file = try raw(rotates: [0, 0]), original = try Data(contentsOf: file)
        let session = await opened(file)
        XCTAssertFalse(UnsavedChanges.pending.contains { $0 === session })
        session.rotate([session.document!.page(at: 0)!], by: 90)
        XCTAssertTrue(UnsavedChanges.pending.contains { $0 === session })
        XCTAssertEqual(try Data(contentsOf: file), original, "保存前不写盘")
        session.discardChanges()
        XCTAssertFalse(UnsavedChanges.pending.contains { $0 === session })
        for _ in 0..<100 where session.document?.page(at: 0)?.rotation != 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.document?.page(at: 0)?.rotation, 0)
    }

    func testFailedSaveLeavesOriginalUntouched() async throws {
        let file = try raw(rotates: [0]), original = try Data(contentsOf: file)
        let session = await opened(file)
        session.rotate([session.document!.page(at: 0)!], by: 90)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        do { try await session.save(); XCTFail("只读文件夹应当保存失败") } catch {}
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertFalse(session.isBusy)
    }

    func testRegressionPDFRechecksRevisionAfterDraft() throws {
        let file = try raw(rotates: [0])
        let revision = try XCTUnwrap(FileRevision(file))
        let draft = try PDFFiles.draft(XCTUnwrap(PDFDocument(url: file)), for: file)
        let other = try Data(contentsOf: raw(rotates: [0, 90]))
        try other.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: revision.date], ofItemAtPath: file.path)
        XCTAssertThrowsError(try PDFFiles.finish(draft, to: file, options: .init(expected: revision))) {
            XCTAssertTrue($0 is FileRevision.Conflict)
        }
        XCTAssertEqual(try Data(contentsOf: file), other)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.folder.path))
    }

    func testRefusesToOverwriteFileChangedElsewhere() async throws {
        let file = try raw(rotates: [0])
        let session = await opened(file)
        session.rotate([session.document!.page(at: 0)!], by: 90)
        let newer = try Data(contentsOf: raw(rotates: [0, 0]))
        try newer.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: file.path)
        do { try await session.save(); XCTFail("应当拒绝覆盖") } catch { XCTAssertTrue(error.localizedDescription.contains("另存为")) }
        XCTAssertEqual(try Data(contentsOf: file), newer)
    }

    func testHistoryTracksSavedPosition() {
        var history = PDFHistory(), log: [Int] = []
        func step(_ value: Int) -> PDFHistory.Step { .init(redo: { log.append(value) }, undo: { log.append(-value) }) }
        history.perform(step(1))
        history.markSaved()
        history.perform(step(2))
        XCTAssertTrue(history.undo())
        XCTAssertFalse(history.isDirty)
        XCTAssertTrue(history.undo())
        XCTAssertTrue(history.isDirty)
        history.perform(step(3)) // 保存过的状态从此回不去
        XCTAssertFalse(history.redo())
        XCTAssertTrue(history.undo())
        XCTAssertTrue(history.isDirty)
        XCTAssertFalse(history.undo())
        XCTAssertEqual(log, [1, 2, -2, -1, 3, -3])
    }

    // MARK: 几何

    func testResizeKeepsRatioAnchorAndLimit() {
        let rect = CGRect(x: 100, y: 100, width: 80, height: 40), limit = CGRect(x: 0, y: 0, width: 400, height: 300)
        XCTAssertEqual(PDFGeometry.resized(rect, corner: (true, true), to: CGPoint(x: 260, y: 150), within: limit), CGRect(x: 100, y: 100, width: 160, height: 80))
        XCTAssertEqual(PDFGeometry.resized(rect, corner: (false, false), to: CGPoint(x: 20, y: 60), within: limit), CGRect(x: 20, y: 60, width: 160, height: 80))
        let huge = PDFGeometry.resized(rect, corner: (true, true), to: CGPoint(x: 4000, y: 4000), within: limit)
        XCTAssertTrue(limit.contains(huge))
        XCTAssertEqual(huge.width / huge.height, 2, accuracy: 0.001)
        let tiny = PDFGeometry.resized(rect, corner: (true, true), to: CGPoint(x: 0, y: 0), within: limit)
        XCTAssertEqual(tiny.height, 14, accuracy: 0.001)
        XCTAssertEqual(PDFGeometry.moved(rect, by: CGPoint(x: -999, y: 999), within: limit).origin, CGPoint(x: 0, y: 260))
    }

    // MARK: 手写与去白底

    func testInkVariesWithSpeedAndSavesVector() throws {
        func stroke(_ step: Double) -> InkStroke { InkStroke(points: (0..<20).map { .init(place: CGPoint(x: Double($0) * 10, y: 20 + sin(Double($0)) * 5), time: Double($0) * step) }) }
        let slow = Ink.smooth(stroke(0.2).points, width: 4, varies: true), fast = Ink.smooth(stroke(0.005).points, width: 4, varies: true)
        XCTAssertGreaterThan(slow.last!.width, fast.last!.width * 1.8)
        XCTAssertTrue(Ink.smooth(stroke(0.005).points, width: 4, varies: false).allSatisfy { $0.width == 4 })
        // 相邻取样点很近，看不出折线
        for (a, b) in zip(fast, fast.dropFirst()) { XCTAssertLessThan(hypot(a.place.x - b.place.x, a.place.y - b.place.y), 4) }
        for varies in [true, false] {
            let data = try XCTUnwrap(Ink.pdf(Ink.path([stroke(0.01), InkStroke(points: [.init(place: CGPoint(x: 5, y: 60), time: 0)])], width: 4, varies: varies), color: .black))
            let page = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
            XCTAssertGreaterThan(page.bounds(for: .mediaBox).width, 185)
            XCTAssertNotNil(region(page) { r, g, b in r < 60 && g < 60 && b < 60 })
        }
        XCTAssertNil(Ink.pdf(Ink.path([], width: 4, varies: true), color: .black))
    }

    func testRemovesPaperWithShadowKeepsInk() throws {
        // 纸面从右上的亮白渐暗到左下的灰，中间一条黑线、一个红圈
        let width = 600, height = 400
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let shade = CGGradient(colorsSpace: nil, colors: [CGColor(srgbRed: 0.66, green: 0.64, blue: 0.6, alpha: 1), CGColor(srgbRed: 0.97, green: 0.96, blue: 0.93, alpha: 1)] as CFArray, locations: nil)!
        context.drawLinearGradient(shade, start: .zero, end: CGPoint(x: width, y: height), options: [])
        context.setLineWidth(7)
        context.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.15, alpha: 1))
        context.move(to: CGPoint(x: 120, y: 120))
        context.addLine(to: CGPoint(x: 320, y: 220))
        context.strokePath()
        context.setStrokeColor(CGColor(srgbRed: 0.85, green: 0.15, blue: 0.12, alpha: 1))
        context.strokeEllipse(in: CGRect(x: 360, y: 180, width: 100, height: 100))
        let result = try XCTUnwrap(SignatureImage.removingPaper(context.makeImage()!, strength: 0.35))
        // 四周裁掉，只留内容
        XCTAssertEqual(CGFloat(result.width), 350, accuracy: 22)
        XCTAssertEqual(CGFloat(result.height), 170, accuracy: 22)
        let canvas = CGContext(data: nil, width: result.width, height: result.height, bitsPerComponent: 8, bytesPerRow: result.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.draw(result, in: CGRect(x: 0, y: 0, width: result.width, height: result.height))
        let bytes = canvas.data!.assumingMemoryBound(to: UInt8.self)
        var clear = 0, dark = 0, red = 0
        for index in 0..<result.width * result.height {
            let r = Int(bytes[index * 4]), g = Int(bytes[index * 4 + 1]), a = Int(bytes[index * 4 + 3])
            if a < 8 { clear += 1 } else if a > 200, r < 90 { dark += 1 } else if a > 200, r > 150, g < 100 { red += 1 }
        }
        XCTAssertGreaterThan(Double(clear) / Double(result.width * result.height), 0.85, "纸面变透明")
        XCTAssertGreaterThan(dark, 1000, "黑色笔画保留")
        XCTAssertGreaterThan(red, 1200, "红色印章保留")
        // 白纸什么都没有
        context.setFillColor(CGColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        XCTAssertNil(SignatureImage.removingPaper(context.makeImage()!, strength: 0.35))
    }

    func testSignatureStoreIsPrivateAndPersistent() throws {
        let home = folder.appendingPathComponent("Signatures")
        let store = SignatureStore(folder: home)
        let first = try store.add(Data("a".utf8), ext: "png")
        Thread.sleep(forTimeInterval: 0.005)
        let second = try store.add(Data("b".utf8), ext: "pdf")
        XCTAssertEqual(SignatureStore(folder: home).items.map(\.lastPathComponent), [second, first].map(\.lastPathComponent))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: home.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        store.remove(first)
        XCTAssertEqual(store.items.count, 1)
    }

    // MARK: 查找

    func testSearchReportsEveryMatchInPageOrderAndReplacesOldSearch() async throws {
        let session = await opened(try raw())
        let search = session.search
        search.visible = true
        search.query = "offset"
        session.find()
        search.query = "needle" // 前一次还没查完就换词，旧结果不能混进来
        session.find()
        for _ in 0..<200 where search.isSearching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(search.matches.map { session.document!.index(for: $0.pages[0]) }, [0, 1, 2, 3])
        XCTAssertTrue(search.matches.allSatisfy { $0.string?.lowercased() == "needle" })
        XCTAssertEqual(search.status, "1/4")
        session.findPrevious()
        XCTAssertEqual(search.status, "4/4")
        session.findNext()
        XCTAssertEqual(search.status, "1/4")
        search.query = "没有这个词"
        session.find()
        for _ in 0..<200 where search.isSearching { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(search.status, "无结果")
        XCTAssertEqual(PDFSearch.variants("工作文档"), ["工作文档", "⼯作⽂档"])
        XCTAssertEqual(PDFSearch.variants("abc"), ["abc"])
    }

    /// 缩略图在后台画，主线程同时增删批注和页面
    func testThumbnailsWhileEditing() async throws {
        let session = await opened(try raw()), document = session.document!
        let box = Box(pages: (0..<4).map { document.page(at: $0)! })
        let drawing = Task.detached { for index in 0..<300 { autoreleasepool { _ = box.pages[index % 4].thumbnail(of: CGSize(width: 120, height: 160), for: .cropBox) } } }
        for index in 0..<150 {
            let page = document.page(at: index % 4)!
            session.mark(page.selection(for: NSRange(location: 0, length: 7))!, .highlight)
            if index % 3 == 0 { session.rotate([page], by: 90) }
            if index % 5 == 0 { session.undo() }
            await Task.yield()
        }
        await drawing.value
        while session.hasUnsavedChanges { session.undo() }
        XCTAssertTrue((0..<4).allSatisfy { document.page(at: $0)!.annotations.count == 1 })
    }
    private struct Box: @unchecked Sendable { let pages: [PDFPage] }

    // MARK: 转 Markdown

    func testMarkdownDraftFromLines() {
        var y: CGFloat = 800
        func line(_ text: String, _ size: CGFloat = 12, left: CGFloat = 50, width: CGFloat = 480, gap: CGFloat = 4) -> PDFToMarkdown.Line {
            y -= size + gap
            return .init(text: text, frame: CGRect(x: left, y: y, width: width, height: size))
        }
        let draft = PDFToMarkdown.markdown([[
            line("合同书", 24, width: 80), line("第一条 范围", 16, width: 90),
            line("甲方委托乙方完成下列工作，双方应当按"), line("照约定履行。", width: 90), line("短行自成一段", width: 90),
            line("• 交付源码", width: 80), line("• 交付文档", width: 80), line("1、签字", width: 60), line("2) 盖章", width: 60),
            line("The quick brown fox keeps run-"), line("ning until night falls over *every* hill in", 11.4), line("the valley."), line("另起一段首行缩进", left: 74, width: 456),
            line("隔开的一段", gap: 30),
        ], []])
        XCTAssertEqual(draft, """
        # 合同书

        ## 第一条 范围

        甲方委托乙方完成下列工作，双方应当按照约定履行。

        短行自成一段

        - 交付源码
        - 交付文档
        1. 签字
        2. 盖章

        The quick brown fox keeps running until night falls over \\*every\\* hill in the valley.

        另起一段首行缩进

        隔开的一段

        """)
        XCTAssertEqual(PDFToMarkdown.markdown([[], []]), "")
    }

    /// 正文 12 磅、标题 14 磅很常见，以前会得到没有 # 的标题
    func testSmallHeadingsHaveLevels() {
        func draft(_ sizes: [CGFloat]) -> [Int] {
            var y: CGFloat = 800
            let lines = sizes.flatMap { size in
                [("标题", size, CGFloat(60)), ("甲方委托乙方完成下列工作，双方应当按照约定履行各自的义务。", 12, 480)].map { text, size, width in
                    y -= size + 20
                    return PDFToMarkdown.Line(text: text, frame: CGRect(x: 50, y: y, width: width, height: size))
                }
            }
            return PDFToMarkdown.markdown([lines]).components(separatedBy: "\n").filter { $0.hasSuffix("标题") }.map { $0.hasPrefix("标题") ? 0 : $0.prefix { $0 == "#" }.count == 0 ? -1 : $0.prefix { $0 == "#" }.count }
        }
        for size in stride(from: CGFloat(13.8), through: 14.6, by: 0.1) { XCTAssertEqual(draft([size]), [1], "\(size) 磅") }
        XCTAssertEqual(draft([13.6]), [0], "只大一点的不算标题")
        XCTAssertEqual(draft([16, 14]), [1, 2])
        XCTAssertEqual(draft([24, 18, 14, 18]), [1, 2, 3, 2])
        XCTAssertEqual(draft([28, 20, 16, 14]), [1, 2, 3, 3])
    }

    func testMarkdownDraftReportsScans() async throws {
        let text = await opened(try raw())
        let draft = await text.markdownDraft()
        XCTAssertEqual(draft?.contains("Needle0 offset page"), true)
        XCTAssertTrue(text.capabilities.contains(.convertToMD))
        let scan = await opened(try raw(rotates: [0, 0], text: false))
        let nothing = await scan.markdownDraft()
        XCTAssertNil(nothing)
        XCTAssertEqual(scan.shell.notice.message?.contains("扫描件"), true)
    }
}
