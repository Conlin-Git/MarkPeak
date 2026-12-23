import Foundation

/// 从搜索结果打开文件时要定位到的地方。文稿打开后由对应引擎取走，只用一次
enum OpenTarget: Equatable, Sendable {
    /// 从 0 开始
    case line(Int)
    case page(Int)

    @MainActor private static var pending: [URL: (target: OpenTarget, query: String)] = [:]
    static let arrived = Notification.Name("AnyPeakOpenTarget")

    @MainActor static func set(_ target: OpenTarget, query: String = "", for url: URL) {
        pending[key(url)] = (target, query)
    }
    /// 已经打开的文稿收到通知后再取
    @MainActor static func announce(_ url: URL) { NotificationCenter.default.post(name: arrived, object: key(url)) }
    @MainActor static func take(for url: URL) -> (target: OpenTarget, query: String)? { pending.removeValue(forKey: key(url)) }
    static func key(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }
}
