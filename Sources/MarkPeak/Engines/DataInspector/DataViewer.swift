import SwiftUI

/// 属性列表、SQLite 和逐行 JSON。扩展名看不出来的按文件头判断
struct DataViewer: View {
    let url: URL
    var document: Binding<EditableTextDocument>?

    var body: some View {
        switch url.pathExtension.lowercased() {
        case "jsonl", "ndjson": JSONLinesViewer(url: url, document: document)
        case "plist": PlistViewer(url: url)
        case "sqlite", "sqlite3", "db", "db3": SQLiteViewer(url: url)
        default:
            if FileKindRouter.head(of: url, count: 16).starts(with: Array("SQLite format 3".utf8)) { SQLiteViewer(url: url) } else { PlistViewer(url: url) }
        }
    }
}
