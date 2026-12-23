import CryptoKit
import Foundation

/// 监听一个文件被其他应用改写。编辑器常用“写临时文件再改名”的方式保存，原来的文件描述符会失效，需要重新打开。
@MainActor
final class FileWatcher {
    private let url: URL
    private let onChange: @MainActor () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var notify: DispatchWorkItem?
    private var retries = 0

    init(_ url: URL, onChange: @escaping @MainActor () -> Void) {
        self.url = url
        self.onChange = onChange
        open()
    }

    deinit {
        source?.cancel()
        notify?.cancel()
    }

    private func open() {
        source?.cancel()
        source = nil
        let descriptor = Darwin.open(url.path, O_EVTONLY)
        guard descriptor >= 0 else {
            // 改名替换的间隙文件会短暂不存在。一直不出现就停下，切回应用时会再检查
            guard retries < 20 else { return }
            retries += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.source == nil else { return }
                self.open()
                if self.source != nil { self.schedule() }
            }
            return
        }
        retries = 0
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename, .revoke], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let source, source === self.source else { return }
                if !source.data.isDisjoint(with: [.delete, .rename, .revoke]) { self.open() }
                self.schedule()
            }
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()
    }

    /// 切回应用时调用：文件曾经消失过就重新开始监听
    func resume() {
        if source == nil { retries = 0; open() }
        schedule()
    }

    /// 连续写入合并成一次
    private func schedule() {
        notify?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.onChange() } }
        notify = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }
}

/// 记下本应用刚写出的内容，避免把自己的保存当成外部改动。只留指纹，不占着内容
enum OwnWrites {
    private struct Mark: Equatable {
        let count: Int, hash: SHA256.Digest
        init(_ data: Data) { (count, hash) = (data.count, SHA256.hash(data: data)) }
    }
    private struct Entry { let time: Date; let mark: Mark; let format: EditableTextDocument.Format?; var file: String? }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recent: [Entry] = []

    static func note(_ data: Data, format: EditableTextDocument.Format? = nil) {
        let entry = Entry(time: Date(), mark: Mark(data), format: format ?? (try? EditableTextDocument(data: data))?.format)
        lock.withLock {
            recent.removeAll { $0.time.timeIntervalSinceNow < -5 }
            recent.append(entry)
            if recent.count > 8 { recent.removeFirst() }
        }
    }

    /// 存盘时拿不到文件位置，由查询的一方给出：哪个文件先在存盘之后变成这份内容，就认定是存到了那里。
    /// 别的文件再变成同样的内容，是外部改动
    static func contains(_ data: Data, at url: URL? = nil) -> Bool {
        guard fresh.contains(where: { $0.mark.count == data.count }) else { return false } // 长度都不同就不用算指纹
        let mark = Mark(data), file = url?.resolvingSymlinksInPath().path
        let changed = file.flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date } ?? .distantPast
        return lock.withLock {
            let same = recent.indices.filter { recent[$0].time.timeIntervalSinceNow >= -5 && recent[$0].mark == mark }
            if file != nil, same.contains(where: { recent[$0].file == file }) { return true }
            guard let free = same.first(where: { file == nil || recent[$0].file == nil }) else { return false }
            // 有些磁盘的修改时间只精确到两秒。内容早就相同、这次没动过的文件不算
            if file != nil, changed >= recent[free].time.addingTimeInterval(-2) { recent[free].file = file }
            return true
        }
    }

    /// 这份内容刚存过盘。保存后立刻又被外部改写时，监听只看得到后一次
    static func contains(text: String, at url: URL? = nil) -> Bool {
        let file = url?.resolvingSymlinksInPath().path
        return fresh.contains { entry in
            guard file == nil || entry.file == nil || entry.file == file, let format = entry.format else { return false }
            // 按当时的编码再写一遍，看是不是同一份
            return (try? EditableTextDocument.encoded(text, as: format)).map(Mark.init) == entry.mark
        }
    }

    private static var fresh: [Entry] { lock.withLock { recent.filter { $0.time.timeIntervalSinceNow >= -5 } } }
}
