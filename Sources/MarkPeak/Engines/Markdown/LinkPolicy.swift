import Foundation
import UniformTypeIdentifiers

/// 点击文稿中的链接时如何处理。文稿可能来自他人，不能一次点击就运行本地程序或脚本。
enum LinkPolicy {
    enum Action: Equatable {
        /// 交给系统默认应用
        case open
        /// 在 MarkPeak 中打开
        case markdown
        /// 可执行内容：只在访达中显示
        case reveal
        /// 其他协议：显示完整地址，由用户确认
        case confirm
        case missing
    }

    private static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "mkdn"]
    private static let webSchemes: Set<String> = ["http", "https", "mailto"]
    private static let executableTypes: [UTType] = [
        .executable, .unixExecutable, .script, .application, .bundle, .pluginBundle, .framework, .systemPreferencesPane,
        .aliasFile, // 访达替身可以指向脚本或应用
    ]
    /// 系统没有登记类型、或类型看不出会执行内容的扩展名
    private static let executableExtensions: Set<String> = [
        "command", "tool", "sh", "bash", "zsh", "csh", "ksh", "fish", "py", "rb", "pl", "php", "js", "ps1", "bat", "cmd", "vbs", "exe", "msi",
        "app", "scpt", "scptd", "applescript", "osax", "workflow", "action", "shortcut", "jar", "jnlp", "pkg", "mpkg", "dmg",
        "terminal", "mobileconfig", "prefpane", "saver", "kext", "qlgenerator", "inetloc", "fileloc", "webloc", "url", "desktop",
    ]

    static func action(for url: URL) -> Action {
        guard url.isFileURL else { return webSchemes.contains(url.scheme?.lowercased() ?? "") ? .open : .confirm }
        // 按链接最终指向的文件判断，避免用普通扩展名的符号链接伪装
        let target = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: target.path) else { return .missing }
        let values = try? target.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey])
        let type = values?.contentType
        if executableExtensions.contains(target.pathExtension.lowercased())
            || executableTypes.contains(where: { type?.conforms(to: $0) == true }) { return .reveal }
        if values?.isDirectory == true {
            // 普通文件夹在访达中打开；.pages 等文稿包可以交给系统，其余包一律只显示
            return values?.isPackage != true || type?.conforms(to: .content) == true ? .open : .reveal
        }
        if markdownExtensions.contains(target.pathExtension.lowercased()) { return .markdown }
        // 类型不明但带可执行权限的文件，系统可能直接在终端运行
        if type?.conforms(to: .content) != true, FileManager.default.isExecutableFile(atPath: target.path) { return .reveal }
        return .open
    }
}
