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

/// 记下本应用刚写出的内容，避免把自己的保存当成外部改动
enum OwnWrites {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recent: [(time: Date, data: Data)] = []

    static func note(_ data: Data) {
        lock.withLock {
            recent.removeAll { $0.time.timeIntervalSinceNow < -5 }
            recent.append((Date(), data))
            if recent.count > 8 { recent.removeFirst() }
        }
    }

    static func contains(_ data: Data) -> Bool {
        lock.withLock { recent.contains { $0.time.timeIntervalSinceNow >= -5 && $0.data == data } }
    }

    /// 这份内容刚存过盘。保存后立刻又被外部改写时，监听只看得到后一次
    static func contains(text: String) -> Bool {
        let items = lock.withLock { recent.filter { $0.time.timeIntervalSinceNow >= -5 }.map(\.data) }
        return items.contains { (try? EditableTextDocument(data: $0))?.text.utf8.elementsEqual(text.utf8) == true }
    }
}
