import Foundation

/// 字数：中日韩文字按字计，其他语言按词计，不含标点和 Markdown 标记。
enum TextCount {
    static func words(in text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if isIdeograph(scalar) {
                count += 1
                inWord = false
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                if !inWord { count += 1 }
                inWord = true
            } else if inWord, "'’._-".unicodeScalars.contains(scalar) || scalar.properties.generalCategory == .nonspacingMark {
                continue // don't、3.14、well-known 算一个词
            } else {
                inWord = false
            }
        }
        return count
    }

    static func words(inMarkdown source: String) -> Int { words(in: plain(source)) }

    static func minutes(for words: Int) -> Int { max(1, (words + 399) / 400) }

    private static let removals: [NSRegularExpression] = [
        #"\A---[ \t]*\r?\n[\s\S]*?\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|\z)"#, // 文首信息
        #"<!--[\s\S]*?-->"#,
        #"^[ \t]*(?:`{3,}|~{3,}).*$"#,       // 围栏行，代码内容仍计入
        #"(?<=\])\([^)\n]*\)"#,               // 链接和图片的地址
        #"^[ \t]*\[[^\]\n]+\]:.*$"#,          // 引用定义
        #"</?[a-zA-Z][^>\n]*>"#,
        #"\[(?:\^[^\]\n]+|![a-zA-Z][\w-]*|[ xX])\]"#, // 脚注标记、提示块标记、任务框
        #"^[ \t]*\d{1,9}[.)][ \t]"#,          // 有序列表的编号
    ].map { try! NSRegularExpression(pattern: $0, options: [.anchorsMatchLines]) }

    static func plain(_ source: String) -> String {
        let text = NSMutableString(string: source)
        for regex in removals {
            regex.replaceMatches(in: text, range: NSRange(location: 0, length: text.length), withTemplate: " ")
        }
        return text as String
    }

    private static func isIdeograph(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x323AF: return true
        default: return false
        }
    }
}
