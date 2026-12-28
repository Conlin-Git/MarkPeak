import AppKit
import Combine

/// 侧栏里的一个文件夹或能打开的文件
struct FolderNode: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    /// 文件为 nil
    var children: [FolderNode]?
    var id: String { url.path }
    var kind: FileKind { FileKindRouter.kind(named: name) ?? .quickLook }

    /// 只留下指定分类的文件，空文件夹一并去掉
    static func filter(_ nodes: [FolderNode], _ category: FileCategory) -> [FolderNode] {
        guard category != .all else { return nodes }
        return nodes.compactMap { node in
            guard let children = node.children else { return category.contains(node.kind) ? node : nil }
            let kept = filter(children, category)
            return kept.isEmpty ? nil : FolderNode(url: node.url, name: node.name, children: kept)
        }
    }
}

struct FolderFile: Identifiable, Equatable, Sendable {
    let url: URL
    /// 相对根目录的路径，用于快速打开时匹配和显示
    let path: String
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var kind: FileKind { FileKindRouter.kind(named: name) ?? .quickLook }
}

enum FolderScanner {
    static let fileLimit = 5_000
    static let folderLimit = 20_000
    private static let skipped: Set<String> = ["node_modules", "bower_components", "__pycache__", "Pods", "DerivedData"]
    /// 从个人目录往下找时不主动进入，避免无端弹出访问授权
    private static let personal: Set<String> = ["Library", "Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Applications"]

    struct Result: Equatable, Sendable {
        var nodes: [FolderNode] = []
        var files: [FolderFile] = []
        var truncated = false
    }

    /// 逐层往下找，数量到上限时先保证浅层完整
    static func scan(_ root: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Result {
        let root = root.standardizedFileURL
        let homePath = home.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        var queue = [root]
        var next = 0
        var files: [URL] = []
        var truncated = false
        while next < queue.count, !Task.isCancelled {
            let folder = queue[next]
            next += 1
            if next > folderLimit || files.count >= fileLimit { truncated = true; break }
            guard let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { continue }
            for item in items {
                let values = try? item.resourceValues(forKeys: Set(keys))
                let known = FileKindRouter.kind(named: item.lastPathComponent) != nil
                if values?.isDirectory == true {
                    let name = item.lastPathComponent
                    // iWork 文稿、rtfd 等是文件包，当作一个文件
                    if values?.isPackage == true, known { files.append(item); continue }
                    guard values?.isPackage != true, values?.isSymbolicLink != true, !skipped.contains(name),
                          !(folder.standardizedFileURL.path == homePath && personal.contains(name)) else { continue }
                    queue.append(item)
                } else if known {
                    files.append(item)
                }
            }
        }
        if files.count > fileLimit { files.removeLast(files.count - fileLimit); truncated = true }
        let depth = root.pathComponents.count
        let entries = files.map { (url: $0, parts: Array($0.standardizedFileURL.pathComponents.dropFirst(depth))) }.filter { !$0.parts.isEmpty }
        let nodes = tree(entries, at: root, level: 0)
        return Result(nodes: nodes, files: flatten(nodes, prefix: ""), truncated: truncated)
    }

    /// 在后台扫描，调用方被取消时一并停下
    static func scanInBackground(_ root: URL) async -> Result {
        let work = Task.detached(priority: .userInitiated) { scan(root) }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private static func tree(_ entries: [(url: URL, parts: [String])], at folder: URL, level: Int) -> [FolderNode] {
        var folders: [String: [(url: URL, parts: [String])]] = [:]
        var result: [FolderNode] = []
        for entry in entries {
            if entry.parts.count == level + 1 {
                result.append(FolderNode(url: entry.url, name: entry.parts[level], children: nil))
            } else {
                folders[entry.parts[level], default: []].append(entry)
            }
        }
        func sorted(_ nodes: [FolderNode]) -> [FolderNode] { nodes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
        let directories = folders.map { name, items in
            let url = folder.appendingPathComponent(name, isDirectory: true)
            return FolderNode(url: url, name: name, children: tree(items, at: url, level: level + 1))
        }
        return sorted(directories) + sorted(result)
    }

    private static func flatten(_ nodes: [FolderNode], prefix: String) -> [FolderFile] {
        // 当前层的文件排在子文件夹前面，快速打开时先看到浅层的
        nodes.filter { $0.children == nil }.map { FolderFile(url: $0.url, path: prefix + $0.name) }
            + nodes.flatMap { node in node.children.map { flatten($0, prefix: prefix + node.name + "/") } ?? [] }
    }
}

/// 一个根目录对应一份列表，同一目录的窗口和标签页共用
@MainActor
final class FolderStore: ObservableObject {
    private static let stores = NSMapTable<NSString, FolderStore>.strongToWeakObjects()

    static func store(for root: URL) -> FolderStore {
        let path = root.resolvingSymlinksInPath().standardizedFileURL
        if let store = stores.object(forKey: path.path as NSString) { return store }
        let store = FolderStore(root: path)
        stores.setObject(store, forKey: path.path as NSString)
        return store
    }

    let root: URL
    let searchableContentChanged = PassthroughSubject<Void, Never>()
    @Published private(set) var content = FolderScanner.Result()
    @Published private(set) var loaded = false
    @Published private(set) var expanded: Set<String> = []

    private let scanner: @Sendable (URL) async -> FolderScanner.Result
    private var scan: Task<Void, Never>?
    /// 上一次扫描开始后又有变动
    private var changed = false
    private var watcher: FolderWatcher?

    init(root: URL, scanner: @escaping @Sendable (URL) async -> FolderScanner.Result = { await FolderScanner.scanInBackground($0) }) {
        self.root = root
        self.scanner = scanner
        refresh()
        watcher = FolderWatcher(root) { [weak self] structural in
            if structural { self?.refresh() }
            self?.searchableContentChanged.send()
        }
    }

    deinit { scan?.cancel() }

    /// 同一时刻最多扫描一次。扫描期间的变动先记下，送出这次的结果后再扫，变动再频繁也能看到列表
    func refresh() {
        guard scan == nil else { changed = true; return }
        changed = false
        scan = Task { [root, scanner, weak self] in
            let start = ContinuousClock.now
            let result = await scanner(root)
            guard !Task.isCancelled else { return }
            self?.finish(result, took: ContinuousClock.now - start)
        }
    }

    private func finish(_ result: FolderScanner.Result, took: Duration) {
        if content != result { content = result }
        loaded = true
        scan = nil
        guard changed else { return }
        // 扫得越久歇得越久，大文件夹一直有变动时不会占满处理器
        scan = Task { [weak self] in
            try? await Task.sleep(for: min(took * 4, .seconds(10)))
            guard !Task.isCancelled, let self else { return }
            self.scan = nil
            self.refresh()
        }
    }

    func toggle(_ node: FolderNode) {
        if expanded.remove(node.id) == nil { expanded.insert(node.id) }
    }

    /// 展开到指定文件所在的位置
    func reveal(_ file: URL) {
        var folder = file.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent()
        var paths: Set<String> = []
        while folder.path.hasPrefix(root.path + "/") {
            paths.insert(folder.path)
            folder.deleteLastPathComponent()
        }
        if !paths.isSubset(of: expanded) { expanded.formUnion(paths) }
    }

    struct Row: Identifiable {
        let node: FolderNode
        let depth: Int
        var id: String { node.id }
    }

    func rows(_ category: FileCategory = .all) -> [Row] {
        var result: [Row] = []
        func add(_ nodes: [FolderNode], _ depth: Int) {
            for node in nodes {
                result.append(Row(node: node, depth: depth))
                if let children = node.children, expanded.contains(node.id) { add(children, depth + 1) }
            }
        }
        add(FolderNode.filter(content.nodes, category), 0)
        return result
    }
}

/// 增删和改名需要重新列目录，单纯写入只通知正在搜索的侧栏。
private final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor (Bool) -> Void
    /// 事件在主线程送达，监听却可能在别的线程释放。交给系统的是这个盒子，由系统持有，监听没了就什么也不做
    private final class Box { weak var watcher: FolderWatcher? }

    init(_ folder: URL, onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
        let box = Box()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                                           retain: { $0.map { UnsafeRawPointer(Unmanaged<Box>.fromOpaque($0).retain().toOpaque()) } },
                                           release: { $0.map { Unmanaged<Box>.fromOpaque($0).release() } }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, _, flags, _ in
            guard let info else { return }
            let changed = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
            let structural = (0..<count).contains { Int(flags[$0]) & changed != 0 }
            guard structural || (0..<count).contains(where: { Int(flags[$0]) & kFSEventStreamEventFlagItemModified != 0 }) else { return }
            guard let watcher = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue().watcher else { return }
            MainActor.assumeIsolated { watcher.onChange(structural) }
        }
        stream = FSEventStreamCreate(nil, callback, &context, [folder.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.8,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
        box.watcher = self
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

/// 快速打开的模糊匹配：按顺序包含每个字符即可，连续、位于词首和文件名里的得分更高
enum FuzzyMatch {
    static func score(_ query: String, _ path: String) -> Int? {
        let needle = Array(query.lowercased().filter { !$0.isWhitespace })
        guard !needle.isEmpty else { return 0 }
        let original = Array(path)
        let hay = original.map { Character($0.lowercased().first.map(String.init) ?? " ") }
        let nameStart = (hay.lastIndex(of: "/") ?? -1) + 1
        func run(from start: Int) -> Int? {
            var total = 0
            var at = start
            var previous = -2
            for char in needle {
                guard let found = hay[at...].firstIndex(of: char) else { return nil }
                total += 1
                if found == previous + 1 { total += 6 }
                if found == 0 || "/ -_.".contains(hay[found - 1]) || (original[found].isUppercase && !original[found - 1].isUppercase) { total += 5 }
                if found >= nameStart { total += 2 }
                if found == nameStart { total += 6 }
                previous = found
                at = found + 1
            }
            return total * 100 - hay.count
        }
        // 优先只在文件名里匹配，匹配不到再用整个路径
        return run(from: nameStart).map { $0 + 1_000 } ?? run(from: 0)
    }

    static func best(_ query: String, in files: [FolderFile], limit: Int = 50) -> [FolderFile] {
        var scored: [(index: Int, score: Int)] = []
        for (index, file) in files.enumerated() {
            if let value = score(query, file.path) { scored.append((index, value)) }
        }
        scored.sort { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
        return scored.prefix(limit).map { files[$0.index] }
    }
}

/// 在文件夹内查找文件名和正文
enum FolderSearch {
    struct Line: Equatable, Sendable {
        /// 从 0 开始的源码行、页码或幻灯片序号
        let number: Int
        let text: String
        var label = ""
        var target: OpenTarget?
    }
    struct Hit: Identifiable, Equatable, Sendable {
        let file: FolderFile
        let lines: [Line]
        var hasMoreLines = false
        var id: String { file.id }
    }
    struct Result: Equatable, Sendable {
        var hits: [Hit] = []
        var truncated = false
    }

    static let linesPerFile = 20
    static let totalLines = 500

    static func run(_ query: String, in files: [FolderFile]) async -> Result {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return Result() }
        let workers = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
        let found = await withTaskGroup(of: (Int, Hit?).self) { group in
            var next = 0
            func add() {
                guard next < files.count, !Task.isCancelled else { return }
                let index = next
                next += 1
                group.addTask { (index, Task.isCancelled ? nil : hit(query, files[index])) }
            }
            for _ in 0..<workers { add() }
            // 按文件顺序收结果。够数并且后面还有，就不用再读剩下的文件
            var waiting: [Int: Hit?] = [:], ready = 0, total = 0
            var result = Result()
            while let (index, hit) = await group.next() {
                waiting[index] = .some(hit)
                while let hit = waiting.removeValue(forKey: ready) {
                    ready += 1
                    guard let hit else { continue }
                    guard total < totalLines else { result.truncated = true; group.cancelAll(); return result }
                    let remaining = totalLines - total
                    if hit.lines.count > remaining {
                        result.hits.append(Hit(file: hit.file, lines: Array(hit.lines.prefix(remaining))))
                        result.truncated = true
                        group.cancelAll()
                        return result
                    }
                    total += max(1, hit.lines.count)
                    result.hits.append(hit)
                }
                add()
            }
            return result
        }
        return found
    }

    private static func hit(_ query: String, _ file: FolderFile) -> Hit? {
        let options: String.CompareOptions = [.caseInsensitive]
        var lines: [Line] = []
        let kind = file.kind
        if SearchableText.canSearch(kind, file.url) {
            if [.pdf, .word, .quickLook].contains(kind) {
                for (index, part) in SearchableText.parts(file.url, kind: kind).enumerated() where part.text.range(of: query, options: options) != nil {
                    // 一页里可能有多处
                    part.text.enumerateLines { line, stop in
                        guard let range = line.range(of: query, options: options) else { return }
                        lines.append(Line(number: index, text: excerpt(line, around: range), label: part.label, target: part.target))
                        if lines.count > linesPerFile { stop = true }
                    }
                    if lines.count > linesPerFile { break }
                }
            } else if let size = try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= SearchableText.sizeLimit,
                      let data = try? Data(contentsOf: file.url), let text = try? EditableTextDocument(data: data).text, text.range(of: query, options: options) != nil {
                var number = 0
                text.enumerateLines { line, stop in
                    if let range = line.range(of: query, options: options) {
                        lines.append(Line(number: number, text: excerpt(line, around: range), target: .line(number)))
                        if lines.count > linesPerFile { stop = true }
                    }
                    number += 1
                }
            }
        }
        guard !lines.isEmpty || file.name.range(of: query, options: options) != nil else { return nil }
        let hasMore = lines.count > linesPerFile
        if hasMore { lines.removeLast() }
        return Hit(file: file, lines: lines, hasMoreLines: hasMore)
    }

    private static func excerpt(_ line: String, around range: Range<String.Index>) -> String {
        let start = line.index(range.lowerBound, offsetBy: -16, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(range.upperBound, offsetBy: 80, limitedBy: line.endIndex) ?? line.endIndex
        return (start > line.startIndex ? "…" : "") + line[start..<end].trimmingCharacters(in: .whitespaces)
    }
}
