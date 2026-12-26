import ImageIO
import PDFKit
import XCTest
@testable import MarkPeak

@MainActor
final class FolderPrintTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("folder-print-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }
    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    func testSelectionInBothDirectionsAndAfterFiltering() {
        let files = ["1.jpg", "2.pdf", "3.jpg", "4.png", "5.pdf"].map(file)
        var selection = FolderSelection()
        selection.toggle(files[4])
        selection.toggle(files[2])
        XCTAssertEqual(selection.marked, [files[4], files[2]])
        selection.extend(to: files[0], in: files, current: nil)
        XCTAssertEqual(selection.ordered(in: files), [files[0], files[1], files[2], files[4]])
        selection.toggle(files[1])
        XCTAssertEqual(selection.ordered(in: files), [files[0], files[2], files[4]])
        selection.selectAll(files)
        selection.retainVisible([files[1], files[4]])
        XCTAssertEqual(selection.ordered(in: files), [files[1], files[4]])
        XCTAssertEqual(files.filter(selection.contains), [files[1], files[4]])
        selection = FolderSelection()
        selection.extend(to: files[3], in: files, current: files[1])
        XCTAssertEqual(selection.marked, Array(files[1...3]))
        XCTAssertEqual(files.filter(selection.contains), Array(files[1...3]))
        selection.toggle(files[2])
        XCTAssertEqual(files.filter(selection.contains), [files[1], files[3]])
    }

    private func pdf() throws -> URL {
        let output = file("2.pdf")
        var rect = CGRect(x: 0, y: 0, width: 300, height: 400)
        let context = try XCTUnwrap(CGContext(output as CFURL, mediaBox: &rect, nil))
        for color in [CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1), CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)] {
            context.beginPDFPage(nil)
            context.setFillColor(color)
            context.fill(rect)
            context.endPDFPage()
        }
        context.closePDF()
        return output
    }

    private func colors(_ document: PDFDocument, _ index: Int) throws -> String {
        let page = try XCTUnwrap(document.page(at: index))
        let size = page.bounds(for: .cropBox).size
        let thumb = page.thumbnail(of: size, for: .cropBox)
        return ImageFixtures.colors(try XCTUnwrap(thumb.cgImage(forProposedRect: nil, context: nil, hints: nil)))
    }

    func testPhotosAndAllPDFPagesPrintInListOrder() async throws {
        let photo = ImageFixtures.quadrants(320, 160)
        let last = ImageFixtures.write([photo], "public.jpeg", to: file("10.JPG"), [kCGImagePropertyOrientation: 6])
        let first = ImageFixtures.write([photo], "public.png", to: file("1.png"))
        let middle = try pdf()
        let originals = try [first, middle, last].map { try Data(contentsOf: $0) }
        let files = FolderScanner.scan(folder).files.map(\.url)
        XCTAssertEqual(files.map(\.lastPathComponent), ["1.png", "2.pdf", "10.JPG"])
        let job = try await FolderPrint.prepare(files)
        XCTAssertEqual(job.skipped, [])
        XCTAssertEqual(job.pageCount, 4)
        let document = try XCTUnwrap(PDFDocument(data: XCTUnwrap(job.data)))
        XCTAssertEqual(try (0..<4).map { try colors(document, $0) }, ["红绿蓝黄", "红红红红", "绿绿绿绿", "蓝红黄绿"])
        XCTAssertEqual(document.page(at: 3)?.bounds(for: .cropBox).size, CGSize(width: 160, height: 320))
        let operation = try job.operation(title: "四页")
        XCTAssertEqual(operation.jobTitle, "四页")
        XCTAssertTrue(operation.showsPrintPanel)
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, originals)
    }

    func testMissingLockedRestrictedAndBrokenFilesAreReported() async throws {
        let good = try pdf(), locked = file("locked.pdf"), restricted = file("restricted.pdf")
        let document = try XCTUnwrap(PDFDocument(url: good))
        XCTAssertTrue(document.write(to: locked, withOptions: [.userPasswordOption: UUID().uuidString, .ownerPasswordOption: UUID().uuidString]))
        XCTAssertTrue(document.write(to: restricted, withOptions: [.ownerPasswordOption: UUID().uuidString, .accessPermissionsOption: NSNumber(value: 0)]))
        let invalid = file("broken.jpg")
        try Data([0, 0]).write(to: invalid)
        let rejected = [locked, restricted, file("gone.pdf"), invalid, file("audio.mp3")]
        let partial = try await FolderPrint.prepare(rejected + [good])
        XCTAssertEqual(partial.pageCount, 2)
        XCTAssertEqual(partial.skipped.count, rejected.count)
        XCTAssertTrue(partial.skipped.contains { $0.contains("不允许打印") })
        XCTAssertTrue(partial.skipped.contains { $0.contains("需要解锁") })
        let empty = try await FolderPrint.prepare(rejected)
        XCTAssertNil(empty.data)
        XCTAssertThrowsError(try empty.operation(title: "不可打印"))
    }

    func testRegressionPartialJPEGNeverPrintsAsComplete() async throws {
        let jpg = ImageFixtures.write([ImageFixtures.quadrants(1800, 1200)], "public.jpeg", to: file("good.jpg"))
        let data = try Data(contentsOf: jpg), partial = file("partial.jpg")
        try data.prefix(data.count * 6 / 10).write(to: partial)
        let trailer = file("trailer.jpg")
        try (data + Data("metadata".utf8)).write(to: trailer)
        let job = try await FolderPrint.prepare([partial, jpg, trailer])
        XCTAssertEqual(job.pageCount, 2)
        XCTAssertEqual(job.skipped.count, 1)
        XCTAssertTrue(job.skipped.first?.contains("partial.jpg") == true)
    }

    func testCancelStopsBeforePreparingMoreFiles() async throws {
        let files = Array(repeating: try pdf(), count: 20)
        let task = Task { try await FolderPrint.prepare(files) }
        task.cancel()
        do { _ = try await task.value; XCTFail("取消后仍生成了任务") }
        catch is CancellationError {}
    }
}
