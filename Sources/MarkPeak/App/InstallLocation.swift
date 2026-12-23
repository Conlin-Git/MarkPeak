import AppKit

/// 从磁盘映像或下载目录直接运行时，建议在「应用程序」里放一份。
/// 默认打开方式和空格预览都认应用的位置，映像推出或文件挪走后就会失效
@MainActor
enum InstallLocation {
    nonisolated static let target = URL(fileURLWithPath: "/Applications/\(AppBrand.packageName).app", isDirectory: true)
    private static let declinedKey = "declinedInstallInApplications"

    /// 隔离运行的副本、磁盘映像和下载目录算临时位置，其他地方是用户自己选的，不打扰
    nonisolated static func isTemporary(_ bundle: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let path = bundle.standardizedFileURL.path
        if path.contains("/AppTranslocation/") || path.hasPrefix(home.appendingPathComponent("Downloads").path + "/") { return true }
        // 外置硬盘可以写，映像只读
        return path.hasPrefix("/Volumes/") && (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    /// 返回 true 时已经放好，正在改用那一份重新打开
    static func offerIfNeeded() -> Bool {
        guard isTemporary(Bundle.main.bundleURL), !FileManager.default.fileExists(atPath: target.path), !UserDefaults.standard.bool(forKey: declinedKey) else { return false }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "把 \(AppBrand.displayName) 放进「应用程序」？"
        alert.informativeText = "现在是从下载的文件或磁盘映像里直接运行的。放进「应用程序」后，默认打开方式、空格预览和自动更新才能一直有效。"
        alert.addButton(withTitle: "放进去并重新打开")
        alert.addButton(withTitle: "暂不")
        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(true, forKey: declinedKey)
            return false
        }
        do {
            try install(Bundle.main.bundleURL, to: target) { try UpdateSignature.verifyIdentity(of: $0) }
            try reopen(target)
            return true
        } catch {
            let failed = NSAlert()
            failed.messageText = "没有放进去"
            failed.informativeText = error.localizedDescription + "\n可以在访达里把 \(AppBrand.displayName) 拖到「应用程序」。"
            failed.runModal()
            return false
        }
    }

    /// 先在目标旁边放好并核对签名，再改名到位。目标已存在时不覆盖
    nonisolated static func install(_ bundle: URL, to target: URL, verify: (URL) throws -> Void) throws {
        let files = FileManager.default
        let staged = target.deletingLastPathComponent().appendingPathComponent(".\(AppBrand.packageName)-\(UUID().uuidString).app", isDirectory: true)
        do {
            try files.copyItem(at: bundle, to: staged)
            try verify(staged)
            // 用户已经允许过这个应用，留着隔离标记会再次从只读的临时位置运行
            let clean = Process()
            clean.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            clean.arguments = ["-dr", "com.apple.quarantine", staged.path]
            clean.standardError = FileHandle.nullDevice
            try clean.run()
            clean.waitUntilExit()
            try files.moveItem(at: staged, to: target)
        } catch {
            try? files.removeItem(at: staged)
            throw error
        }
    }

    /// 等当前进程退出后打开新位置的那一份
    private static func reopen(_ target: URL) throws {
        let wait = Process()
        wait.executableURL = URL(fileURLWithPath: "/bin/bash")
        wait.arguments = ["-c", "for _ in $(seq 150); do kill -0 \"$1\" 2>/dev/null || break; sleep 0.2; done; open \"$2\"", "bash", String(ProcessInfo.processInfo.processIdentifier), target.path]
        try wait.run()
        NSApp.terminate(nil)
    }
}
