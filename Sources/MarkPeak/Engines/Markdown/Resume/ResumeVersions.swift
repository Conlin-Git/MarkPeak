import Foundation

/// 一份主简历，按岗位复制出多个版本。版本文件放在同一文件夹，文首信息的 base 记录主简历的文件名
enum ResumeVersions {
    struct Version: Identifiable, Equatable, Sendable {
        let url: URL
        /// 主简历为空
        let job: String
        let isMain: Bool
        var id: String { url.path }
        var title: String { isMain ? "主简历" : job.isEmpty ? url.deletingPathExtension().lastPathComponent : job }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func main(for file: URL, base: String) -> URL {
        base.isEmpty ? file : file.deletingLastPathComponent().appendingPathComponent(base)
    }

    /// 同一文件夹里属于同一份主简历的所有版本，主简历排在最前
    static func all(for file: URL, base: String) -> [Version] {
        let main = main(for: file, base: base)
        let folder = file.deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        var result: [Version] = []
        if FileManager.default.fileExists(atPath: main.path) { result.append(Version(url: main, job: "", isMain: true)) }
        for item in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending })
        where FileKindRouter.extensions[.markdown]!.contains(item.pathExtension.lowercased()) && item.lastPathComponent != main.lastPathComponent {
            guard let size = try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 1_000_000,
                  let text = try? EditableTextDocument(data: Data(contentsOf: item)).text,
                  FrontMatter.value("base", in: text) == main.lastPathComponent else { continue }
            result.append(Version(url: item, job: FrontMatter.value("job", in: text) ?? "", isMain: false))
        }
        return result
    }

    /// 复制出针对某个岗位的版本，不覆盖已有文件
    static func create(from text: String, file: URL, base: String, job: String) throws -> URL {
        let job = job.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !job.isEmpty else { throw Failure(message: "请填写岗位名称。") }
        let main = main(for: file, base: base)
        let safe = job.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: " ")
        let target = file.deletingLastPathComponent().appendingPathComponent("\(main.deletingPathExtension().lastPathComponent)-\(safe).md")
        guard !FileManager.default.fileExists(atPath: target.path) else { throw Failure(message: "已经有「\(target.lastPathComponent)」了，请换一个名称。") }
        let copy = FrontMatter.setting([("job", job), ("base", main.lastPathComponent)], in: text)
        try Data(copy.utf8).write(to: target, options: .withoutOverwriting)
        return target
    }

    struct Change: Identifiable, Equatable {
        enum Kind { case same, removed, added, skipped }
        let id: Int
        let kind: Kind
        let text: String
    }

    /// 逐行比较正文，忽略文首信息和空行。没有变化的长段落折叠，只留前后各一行
    static func compare(_ main: String, _ version: String) -> [Change] {
        func lines(_ text: String) -> [String] {
            FrontMatter.body(of: text).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let old = lines(main), new = lines(version)
        let difference = new.difference(from: old)
        var removed: Set<Int> = [], added: Set<Int> = []
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var rows: [(Change.Kind, String)] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) { rows.append((.removed, old[i])); i += 1 } else if j < new.count, added.contains(j) { rows.append((.added, new[j])); j += 1 } else {
                rows.append((.same, new[j]))
                i += 1
                j += 1
            }
        }
        // 标题帮助判断改动属于哪段经历，折叠时保留最近的一个
        var result: [(Change.Kind, String)] = []
        var index = 0
        while index < rows.count {
            guard rows[index].0 == .same else { result.append(rows[index]); index += 1; continue }
            var end = index
            while end < rows.count, rows[end].0 == .same { end += 1 }
            let block = Array(rows[index..<end])
            if block.count <= 3 {
                result += block
            } else {
                if index > 0 { result.append(block[0]) }
                var tail: [(Change.Kind, String)] = []
                if end < rows.count {
                    let last = block[block.count - 1]
                    if !last.1.hasPrefix("#"), let heading = block.last(where: { $0.1.hasPrefix("#") }), index == 0 || heading.1 != block[0].1 { tail.append(heading) }
                    tail.append(last)
                }
                let hidden = block.count - (index > 0 ? 1 : 0) - tail.count
                if hidden > 0 { result.append((.skipped, "\(hidden) 行相同")) }
                result += tail
            }
            index = end
        }
        return result.enumerated().map { Change(id: $0.offset, kind: $0.element.0, text: $0.element.1) }
    }
}
