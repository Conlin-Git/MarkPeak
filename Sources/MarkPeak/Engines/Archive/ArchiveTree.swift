import Foundation

/// 压缩包里的一个文件或文件夹。中间缺的文件夹自动补上
final class ArchiveNode: NSObject, @unchecked Sendable {
    let name: String
    private(set) weak var parent: ArchiveNode?
    private(set) var children: [ArchiveNode] = []
    fileprivate(set) var entry: ArchiveEntry?
    /// 文件夹是里面所有文件的合计
    private(set) var size: Int64 = 0
    private(set) var packed: Int64?
    private(set) var count = 0
    private var table: [String: ArchiveNode]? = [:]

    init(_ name: String, parent: ArchiveNode? = nil) { (self.name, self.parent) = (name, parent) }

    var isFolder: Bool { entry.map { $0.kind == .folder } ?? true || !children.isEmpty }
    var path: String { parent.flatMap { $0.parent == nil ? name : $0.path + "/" + name } ?? name }
    var folderPath: String { parent.flatMap { $0.parent == nil ? nil : $0.path } ?? "" }
    var isEncrypted: Bool { entry?.encrypted == true }

    static func tree(_ entries: [ArchiveEntry]) -> ArchiveNode {
        let root = ArchiveNode("")
        // macOS 压缩时附带的资源信息，对用户没有意义
        for entry in entries where !entry.path.isEmpty && entry.path[0] != "__MACOSX" {
            var node = root
            for part in entry.path { node = node.child(part) }
            // 同一路径出现两次时，后面的是更新过的版本
            if node.entry == nil || entry.kind != .folder { node.entry = entry }
        }
        root.finish()
        return root
    }

    private func child(_ name: String) -> ArchiveNode {
        if let found = table?[name] { return found }
        let created = ArchiveNode(name, parent: self)
        table?[name] = created
        children.append(created)
        return created
    }

    private func finish() {
        table = nil
        children.forEach { $0.finish() }
        children.sort { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if children.isEmpty {
            (size, packed, count) = (entry?.size ?? 0, entry?.packed, isFolder ? 0 : 1)
        } else {
            size = Self.total(children)
            packed = children.reduce(Int64?.some(0)) { sum, child in child.isFolder && child.count == 0 ? sum : sum.flatMap { value in child.packed.map { Self.add(value, $0) } } }
            count = children.reduce(0) { $0 + $1.count }
        }
    }

    /// 大小是压缩包自己写的，可以大得离谱，加到头就停住
    static func total(_ nodes: [ArchiveNode]) -> Int64 { nodes.reduce(0) { add($0, $1.size) } }
    private static func add(_ first: Int64, _ second: Int64) -> Int64 {
        let (sum, overflow) = first.addingReportingOverflow(second)
        return overflow ? .max : sum
    }

    func forEach(_ visit: (ArchiveNode) -> Void) {
        visit(self)
        children.forEach { $0.forEach(visit) }
    }

    func search(_ query: String, limit: Int = 5_000) -> [ArchiveNode] {
        var found: [ArchiveNode] = []
        func walk(_ node: ArchiveNode) {
            for child in node.children {
                if found.count >= limit || Task.isCancelled { return }
                if child.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil { found.append(child) }
                walk(child)
            }
        }
        walk(self)
        return found
    }

    func find(_ path: [String]) -> ArchiveNode? {
        path.reduce(Optional(self)) { node, name in node?.children.first { $0.name == name } }
    }

    /// 链接指向的文件。通向压缩包外面或不存在时返回 nil
    func target(of node: ArchiveNode) -> ArchiveNode? {
        switch node.entry?.kind {
        case .hardlink(let path): return find(path)
        case .symlink(let destination):
            guard !destination.hasPrefix("/") else { return nil }
            var path = node.entry!.path.dropLast()
            for part in destination.split(separator: "/") where part != "." {
                if part == ".." { guard path.popLast() != nil else { return nil } } else { path.append(String(part)) }
            }
            return find(Array(path))
        default: return node
        }
    }

    /// 选中的项目各自作为顶层解压，里面的层级不变。选了文件夹又选了它里面的文件时不重复
    func plan(_ nodes: [ArchiveNode]) -> [Int: [String]] {
        var plan: [Int: [String]] = [:], links: [(index: Int, source: [String])] = [], names: Set<String> = []
        let chosen = Set(nodes.map(ObjectIdentifier.init))
        func covered(_ node: ArchiveNode) -> Bool {
            var parent = node.parent
            while let current = parent { if chosen.contains(ObjectIdentifier(current)) { return true }; parent = current.parent }
            return false
        }
        func add(_ node: ArchiveNode, _ path: [String]) {
            if let entry = node.entry {
                plan[entry.index] = path
                if case .hardlink(let source) = entry.kind { links.append((entry.index, source)) }
            }
            node.children.forEach { add($0, path + [$0.name]) }
        }
        for node in nodes where !covered(node) {
            // 搜索结果里可能同时选中不同文件夹下的同名项目
            let base = (node.name as NSString).deletingPathExtension, ext = (node.name as NSString).pathExtension
            var name = node.name, number = 2
            while !names.insert(name.lowercased()).inserted { name = ext.isEmpty ? "\(node.name) \(number)" : "\(base) \(number).\(ext)"; number += 1 }
            add(node, [name])
        }
        // 硬链接没有自己的内容，原文件不在选中范围时改为取原文件
        for link in links {
            guard let index = find(link.source)?.entry?.index, plan[index] == nil else { continue }
            plan[index] = plan.removeValue(forKey: link.index)
        }
        return plan
    }
}
