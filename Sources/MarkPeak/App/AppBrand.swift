import Foundation

/// 用户看到的名称。Bundle ID、可执行文件、更新仓库和附件仍沿用 MarkPeak，旧版本才能继续更新
enum AppBrand {
    static let displayName = "AnyPeak"
    /// 更新包和仓库使用的名称，不能改
    static let packageName = "MarkPeak"
}
