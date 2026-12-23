import AppKit

/// 预览时取出的临时文件，邮件附件和数据库副本也放在这里。窗口关闭或应用退出时删除，异常退出留下的由下次使用时清掉
final class ArchiveCache: Sendable {
    static let base = FileManager.default.temporaryDirectory.appendingPathComponent("AnyPeak-Archive", isDirectory: true)
    private static let prepare: Void = {
        sweep()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            for item in (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] where item.lastPathComponent.hasPrefix("\(getpid())-") {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }()

    /// 名字以进程号开头，只删进程已经不在的，正在运行的另一个 AnyPeak 不受影响
    static func sweep() {
        for item in (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] {
            let owner = item.lastPathComponent.split(separator: "-").first.flatMap { pid_t($0) } ?? 0
            if owner == 0 || kill(owner, 0) != 0 && errno == ESRCH { try? FileManager.default.removeItem(at: item) }
        }
    }

    let folder: URL

    init() {
        _ = Self.prepare
        folder = Self.base.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true)
    }
    deinit { remove() }

    /// 建一个空目录，每个文件单独放，名字才能保持原样
    func slot() throws -> URL {
        let slot = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return slot
    }
    func remove() { try? FileManager.default.removeItem(at: folder) }
}
