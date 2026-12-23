import Foundation

/// 记住每篇文稿读到的源码行，下次打开时回到原处。只保留最近 300 篇。
@MainActor
enum ReadingPositions {
    private static let key = "readingPositions"
    private static let limit = 300
    static var defaults = UserDefaults.standard

    private static func name(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

    static func line(for url: URL) -> Double? {
        let entry = (defaults.dictionary(forKey: key)?[name(url)] as? [Double]) ?? []
        guard entry.count == 2, entry[0].isFinite, entry[0] > 0 else { return nil }
        return entry[0]
    }

    static func save(_ line: Double, for url: URL) {
        var all = defaults.dictionary(forKey: key) as? [String: [Double]] ?? [:]
        let path = name(url)
        if line > 0 {
            all[path] = [line, Date().timeIntervalSince1970]
        } else if all.removeValue(forKey: path) == nil {
            return
        }
        if all.count > limit {
            for (old, _) in all.sorted(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }).prefix(all.count - limit) { all[old] = nil }
        }
        defaults.set(all, forKey: key)
    }
}
