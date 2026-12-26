import Foundation

/// 记录打开时对应的文件。仅看修改时间无法识别保留原时间的文件替换。
struct FileRevision: Equatable, Sendable {
    let date: Date
    let size: UInt64
    private let number: UInt64?

    init?(_ url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
              let date = attributes[.modificationDate] as? Date, let size = attributes[.size] as? NSNumber else { return nil }
        self.date = date
        self.size = size.uint64Value
        number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    func check(_ url: URL) throws {
        guard self == FileRevision(url) else { throw Conflict(name: url.lastPathComponent) }
    }

    struct Conflict: LocalizedError {
        let name: String
        var errorDescription: String? { "「\(name)」已被其他应用修改或移走，没有覆盖。请重新打开或另存为其他文件。" }
    }
}
