import AppKit

@MainActor
enum Workspace {
    /// 在当前窗口旁以标签页打开，已经打开的直接切过去
    static func open(_ url: URL, line: Int? = nil, at place: OpenTarget? = nil, query: String = "", beside window: NSWindow?) {
        let target = url.resolvingSymlinksInPath().standardizedFileURL
        if let line = line ?? { if case .line(let line) = place { return line }; return nil }(), FileKindRouter.kind(of: target) == .markdown { MarkdownSession.jump(to: line, in: target) }
        else if let place { OpenTarget.set(place, query: query, for: target) }
        NSDocumentController.shared.openDocument(withContentsOf: openable(url), display: true) { document, already, error in
            if let error {
                MarkdownSession.jump(to: nil, in: target)
                _ = OpenTarget.take(for: target)
                if let window { NSAlert(error: error).beginSheetModal(for: window) } else { NSAlert(error: error).runModal() }
                return
            }
            guard let opened = document?.windowControllers.first?.window else { return }
            if !already, let window, opened !== window, window.tabGroup?.windows.contains(opened) != true {
                window.addTabbedWindow(opened, ordered: .above)
            }
            opened.makeKeyAndOrderFront(nil)
            MarkdownSession.opened(target)
            OpenTarget.announce(target)
        }
    }

    /// 系统不能直接打开符号链接（如 CLAUDE.md 指向 AGENTS.md），换成它指向的文件
    nonisolated static func openable(_ url: URL) -> URL {
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true else { return url }
        return url.resolvingSymlinksInPath().standardizedFileURL
    }

    static func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    /// 能打开这个文件的其他应用，默认应用排在最前
    static func otherApps(for url: URL) -> [URL] {
        let own = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let first = NSWorkspace.shared.urlForApplication(toOpen: url)
        let all = (first.map { [$0] } ?? []) + NSWorkspace.shared.urlsForApplications(toOpen: url)
        var seen: Set<URL> = [own]
        return all.filter { seen.insert($0.resolvingSymlinksInPath().standardizedFileURL).inserted }.prefix(12).map { $0 }
    }
}
