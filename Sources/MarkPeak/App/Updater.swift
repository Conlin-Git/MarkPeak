import AppKit

/// 通过 GitHub Releases 检查更新（参考 Twig）：启动和常驻期间每天自动检查一次，菜单可手动检查。
/// 安装时下载 MarkPeak-<版本>.zip，校验包标识、版本与签名后，在应用退出后原位替换并重新打开，本机始终只保留一份。
@MainActor
final class Updater {
    static let shared = Updater()

    let schedule = UpdateSchedule(prefix: "MarkPeak")
    private var checking = false
    private var installing = false
    /// 等待应用退出后替换文件的脚本
    private var relauncher: Process?

    var repository: String {
        Bundle.main.object(forInfoDictionaryKey: "MarkPeakUpdateRepository") as? String ?? "Conlin-Git/MarkPeak"
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func checkOnLaunchIfNeeded() {
        schedule.start { [weak self] in
            Task { await self?.check(userInitiated: false) }
        }
    }

    func check(userInitiated: Bool) async {
        guard !UpdateSchedule.hosted, !checking else { return }
        guard !installing, relauncher == nil else {
            if !userInitiated { schedule.reschedule(minimum: 60) }
            return
        }
        if !userInitiated, NSApp.modalWindow != nil {
            schedule.reschedule(minimum: 60)
            return
        }
        checking = true
        defer { checking = false }
        do {
            let release = try await fetchLatest()
            guard !release.draft, !release.prerelease, release.version != nil, release.archive != nil else {
                throw UpdateError("正式版缺少有效的安装包或签名。")
            }
            if !userInitiated, NSApp.modalWindow != nil {
                schedule.reschedule(minimum: 60)
                return
            }
            schedule.complete(success: true)
            guard release.isNewer(than: currentVersion) else {
                if userInitiated {
                    alert("已是最新版本", "\(AppBrand.displayName) \(currentVersion) 是目前的最新版本。")
                }
                return
            }
            let version = release.version?.description ?? release.tagName
            guard schedule.shouldPrompt(version, manual: userInitiated) else { return }
            offer(release, version: version)
        } catch {
            schedule.complete(success: false)
            if userInitiated { alert("无法检查更新", error.localizedDescription) }
        }
    }

    private func fetchLatest() async throws -> ReleaseInfo {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            throw UpdateError("更新仓库配置无效：\(repository)")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("MarkPeak/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw UpdateError("还没有发布任何版本。") }
        guard status == 200 else { throw UpdateError("GitHub 返回 HTTP \(status)。") }
        return try ReleaseInfo.decode(data)
    }

    private func offer(_ release: ReleaseInfo, version: String) {
        let alert = NSAlert()
        alert.messageText = "\(AppBrand.displayName) \(version) 已发布"
        var notes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if notes.count > 1200 { notes = String(notes.prefix(1200)) + "…" }
        alert.informativeText = "当前版本 \(currentVersion)。" + (notes.isEmpty ? "" : "\n\n" + notes)
        alert.addButton(withTitle: release.archive == nil ? "查看发布页" : "安装并重新打开")
        alert.addButton(withTitle: "稍后提醒")
        alert.addButton(withTitle: "跳过此版本")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let archive = release.archive {
                installing = true
                Task {
                    defer { installing = false }
                    await install(archive.browserDownloadUrl, version: version, page: release.htmlUrl)
                }
            } else {
                NSWorkspace.shared.open(release.htmlUrl)
            }
        case .alertThirdButtonReturn:
            schedule.skip(version)
        default:
            break
        }
    }

    // MARK: - 安装

    private func install(_ archive: URL, version: String, page: URL) async {
        let progress = ProgressPanel(title: "正在下载 \(AppBrand.displayName) \(version)…")
        progress.show()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("MarkPeakUpdate-\(UUID().uuidString)", isDirectory: true)
        do {
            let newApp = try await download(archive, to: work, expectedVersion: version)
            progress.close()
            try relaunch(replacingWith: newApp, work: work)
        } catch {
            progress.close()
            try? FileManager.default.removeItem(at: work)
            let alert = NSAlert()
            alert.messageText = "更新失败"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "打开发布页")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(page) }
        }
    }

    /// 下载并解压，校验包标识、版本与签名完整性，返回解压出的 MarkPeak.app。
    private func download(_ url: URL, to work: URL, expectedVersion: String) async throws -> URL {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("MarkPeak/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (file, response) = try await URLSession.shared.download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("下载失败。") }
        let zip = work.appendingPathComponent(AppBrand.packageName + ".zip")
        try FileManager.default.moveItem(at: file, to: zip)
        try await UpdateSignature.verify(zip, from: url)
        return try await Task.detached(priority: .userInitiated) { [currentVersion] in
            try Self.unpack(work: work, zip: zip, expectedVersion: expectedVersion, currentVersion: currentVersion)
        }.value
    }

    nonisolated private static func unpack(work: URL, zip: URL, expectedVersion: String, currentVersion: String) throws -> URL {
        let unpacked = work.appendingPathComponent("unpacked", isDirectory: true)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        guard let app = try FileManager.default.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }),
              let bundle = Bundle(url: app) else { throw UpdateError("下载的安装包里没有应用。") }
        guard bundle.object(forInfoDictionaryKey: "OtohaHostProtocol") == nil, bundle.bundleIdentifier == Bundle.main.bundleIdentifier else { throw UpdateError("下载的应用不是 \(AppBrand.displayName)。") }
        let downloaded = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        guard downloaded == expectedVersion else { throw UpdateError("安装包版本与发布版本不一致。") }
        guard let new = AppVersion(downloaded), let old = AppVersion(currentVersion), new > old else {
            throw UpdateError("下载的版本（\(downloaded)）不比当前版本 \(currentVersion) 新。")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try UpdateSignature.verifyIdentity(of: app)
        return app
    }

    /// 退出后由脚本原位替换应用并重新打开；替换失败时恢复旧版本。
    private func relaunch(replacingWith newApp: URL, work: URL) throws {
        let target = Bundle.main.bundleURL
        let parent = target.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parent.path) else {
            throw UpdateError("没有权限替换 \(target.path)。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", Self.relaunchScript(pid: ProcessInfo.processInfo.processIdentifier, target: target, newApp: newApp, work: work)]
        // 正常更新时应用已经退出，收不到这个回调。用户取消退出，或一直停在保存提示时，脚本等待超时后回到这里
        process.terminationHandler = { _ in
            DispatchQueue.main.async { Updater.shared.relaunchDidNotHappen(work: work) }
        }
        try process.run()
        relauncher = process
        NSApp.terminate(nil)
    }

    private func relaunchDidNotHappen(work: URL) {
        relauncher = nil
        try? FileManager.default.removeItem(at: work)
        alert("更新没有完成", "\(AppBrand.displayName) 没有退出，已保留当前版本 \(currentVersion)。处理好未保存的文稿后，可以重新检查更新。")
    }

    nonisolated static func relaunchScript(pid: Int32, target: URL, newApp: URL, work: URL, attempts: Int = 300) -> String {
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let backup = target.path + ".old"
        let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        return """
        attempts=0
        while kill -0 \(pid) 2>/dev/null; do
            attempts=$((attempts+1))
            if [ "$attempts" -ge \(attempts) ]; then rm -rf \(quote(work.path)); exit 1; fi
            sleep 0.2
        done
        rm -rf \(quote(backup))
        if mv \(quote(target.path)) \(quote(backup)) && mv \(quote(newApp.path)) \(quote(target.path)); then
            rm -rf \(quote(backup))
        else
            [ -d \(quote(backup)) ] && [ ! -d \(quote(target.path)) ] && mv \(quote(backup)) \(quote(target.path))
        fi
        xattr -dr com.apple.quarantine \(quote(target.path)) 2>/dev/null
        \(lsregister) -f \(quote(target.path))
        open \(quote(target.path))
        rm -rf \(quote(work.path))
        """
    }

    nonisolated private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError("\((tool as NSString).lastPathComponent) 执行失败（退出码 \(process.terminationStatus)）。")
        }
    }

    private func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }
}

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// 点分版本号，如 1.2.10；可带 v 前缀。
struct AppVersion: Comparable, CustomStringConvertible {
    let components: [Int]

    init?(_ string: String) {
        var text = string.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 != nil }) else { return nil }
        components = parts.map { $0! }
    }

    var description: String { components.map(String.init).joined(separator: ".") }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let a = index < lhs.components.count ? lhs.components[index] : 0
            let b = index < rhs.components.count ? rhs.components[index] : 0
            if a != b { return a < b }
        }
        return false
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool { !(lhs < rhs) && !(rhs < lhs) }
}

/// GitHub `releases/latest` 响应中用到的字段。
struct ReleaseInfo: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadUrl: URL
    }

    let tagName: String
    let name: String?
    let body: String?
    let htmlUrl: URL
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    var version: AppVersion? { AppVersion(tagName) }

    // 托管 ZIP 和独立 ZIP 可能出现在同一条 Release 中。
    var archive: Asset? {
        guard let version, version.components.count == 3, tagName == "v\(version)" else { return nil }
        let name = "MarkPeak-\(version).zip"
        let base = "https://github.com/Conlin-Git/MarkPeak/releases/download/\(tagName)/"
        func asset(_ file: String) -> Asset? {
            assets.first { $0.name == file && $0.browserDownloadUrl.absoluteString == base + file }
        }
        guard asset(name + ".sig") != nil else { return nil }
        return asset(name)
    }

    static func decode(_ data: Data) throws -> ReleaseInfo {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ReleaseInfo.self, from: data)
    }

    /// 仅在正式版本且高于当前版本时视为可更新。
    func isNewer(than current: String) -> Bool {
        guard !draft, !prerelease, let latest = version, let installed = AppVersion(current) else { return false }
        return latest > installed
    }
}

/// 下载期间的小进度面板。
@MainActor
private final class ProgressPanel {
    private let panel: NSPanel

    init(title: String) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 90),
                        styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "软件更新"
        let label = NSTextField(labelWithString: title)
        let indicator = NSProgressIndicator()
        indicator.style = .bar
        indicator.isIndeterminate = true
        indicator.startAnimation(nil)
        let stack = NSStackView(views: [label, indicator])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 16, right: 20)
        indicator.widthAnchor.constraint(equalToConstant: 280).isActive = true
        panel.contentView = stack
        panel.center()
    }

    func show() { panel.makeKeyAndOrderFront(nil) }
    func close() { panel.close() }
}
