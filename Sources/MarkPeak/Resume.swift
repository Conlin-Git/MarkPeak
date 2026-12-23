import Foundation

/// 当前文稿的简历设置和分页结果，由 markpeak.js 的 layoutResume() 给出
struct ResumeState: Equatable {
    enum Style: String, CaseIterable, Identifiable {
        case classic, modern, serif
        var id: String { rawValue }
        var title: String {
            switch self {
            case .classic: return "经典"
            case .modern: return "简约"
            case .serif: return "宋体"
            }
        }
    }

    static let colors: [(name: String, hex: String)] = [
        ("藏青", "#1F4E8C"), ("墨绿", "#1E6B4F"), ("酒红", "#8C2F39"), ("棕褐", "#8A5A1F"), ("石墨", "#2B2D33"),
    ]

    var style = Style.classic
    var color = "#1F4E8C"
    var photo = ""
    var photoWidth = 26.0
    var crop = PictureCrop.Photo()
    var photoLeft = false
    var onePage = false
    var job = ""
    /// 针对岗位的版本记录主简历的文件名，主简历为空
    var base = ""
    var name = ""
    var pages = 1
    /// 智能一页压到最紧仍放不下的行数
    var overflow = 0

    init() {}

    init?(_ value: Any?) {
        guard let dict = value as? [String: Any] else { return nil }
        style = Style(rawValue: dict["style"] as? String ?? "") ?? .classic
        color = dict["color"] as? String ?? color
        photo = dict["photo"] as? String ?? ""
        photoWidth = (dict["photoWidth"] as? NSNumber)?.doubleValue ?? photoWidth
        let number = { (key: String, fallback: Double) in (dict[key] as? NSNumber)?.doubleValue ?? fallback }
        crop = PictureCrop.Photo(zoom: number("photoZoom", 1), turn: number("photoTurn", 0), x: number("photoX", 50), y: number("photoY", 50),
                                 shape: PictureCrop.Photo.Shape(rawValue: dict["photoShape"] as? String ?? "") ?? .rect)
        photoLeft = dict["photoSide"] as? String == "left"
        onePage = dict["onePage"] as? Bool ?? false
        job = dict["job"] as? String ?? ""
        base = dict["base"] as? String ?? ""
        name = dict["name"] as? String ?? ""
        pages = (dict["pages"] as? NSNumber)?.intValue ?? 1
        overflow = (dict["overflow"] as? NSNumber)?.intValue ?? 0
    }

    var status: String {
        if overflow > 0 { return "超出一页约 \(overflow) 行" }
        return pages == 1 ? "共 1 页" : "共 \(pages) 页"
    }

    /// 投递用的文件名：姓名-岗位
    var fileName: String? {
        let clean = { (text: String) in
            text.components(separatedBy: CharacterSet(charactersIn: "/:\\\n\t")).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        }
        let name = clean(name)
        guard !name.isEmpty else { return nil }
        let job = clean(job)
        return "\(name)-\(job.isEmpty ? "简历" : job)"
    }
}

/// 读写文首信息里的单行「键: 值」，其余内容原样保留
enum FrontMatter {
    private static let pattern = try! NSRegularExpression(pattern: #"\A---[ \t]*\r?\n(?:([\s\S]*?)\r?\n)?(?:---|\.\.\.)[ \t]*(?:\r?\n|\z)"#)

    /// 第一行不是「键: 值」时，开头的 --- 是分割线
    private static func block(in text: String) -> (range: NSRange, lines: [String])? {
        let string = text as NSString
        guard let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: string.length)) else { return nil }
        let body = match.range(at: 1).location == NSNotFound ? "" : string.substring(with: match.range(at: 1))
        let lines = body.isEmpty ? [] : body.components(separatedBy: "\n")
        if let first = lines.first(where: { !$0.hasPrefix("#") }),
           first.range(of: #"^["'\p{L}\p{N}_][^:]*:(\s|$)"#, options: .regularExpression) == nil { return nil }
        return (match.range, lines)
    }

    static func value(_ key: String, in text: String) -> String? {
        guard let line = block(in: text)?.lines.first(where: { $0.lowercased().hasPrefix(key + ":") }) else { return nil }
        let value = line.dropFirst(key.count + 1)
        // 引号里的 # 是内容，不是注释
        if let quoted = value.trimmingCharacters(in: .whitespaces).wholeMatch(of: #/(["'])(.*?)\1(?:\s+\#.*)?/#) { return String(quoted.2) }
        return value.replacingOccurrences(of: #"\s+#.*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    static func body(of text: String) -> String {
        guard let block = block(in: text) else { return text }
        return (text as NSString).substring(from: NSMaxRange(block.range))
    }

    /// 值为 nil 时删除这一项
    static func setting(_ values: [(key: String, value: String?)], in text: String) -> String {
        let found = block(in: text)
        var lines = found?.lines ?? []
        for (key, value) in values {
            let index = lines.firstIndex { $0.lowercased().hasPrefix(key + ":") }
            switch (index, value) {
            case (let index?, let value?): lines[index] = "\(key): \(quoted(value))"
            case (let index?, nil): lines.remove(at: index)
            case (nil, let value?): lines.append("\(key): \(quoted(value))")
            case (nil, nil): break
            }
        }
        let rest = found.map { (text as NSString).substring(from: NSMaxRange($0.range)) } ?? text
        guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return found == nil ? text : String(rest.drop { $0 == "\n" })
        }
        return "---\n" + lines.joined(separator: "\n") + "\n---\n" + (found == nil ? "\n" : "") + rest
    }

    /// 含 YAML 特殊字符的值加引号
    private static func quoted(_ value: String) -> String {
        if value.range(of: #"^[\p{L}\p{N}_./][\p{L}\p{N}_ ./()（）+-]*$"#, options: .regularExpression) != nil, value.last != " " { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ") + "\""
    }
}

enum ResumeTemplate: String, CaseIterable, Identifiable {
    case experienced, graduate
    var id: String { rawValue }
    var title: String { self == .experienced ? "社招简历" : "应届简历" }

    var text: String {
        switch self {
        case .experienced:
            return """
            ---
            resume: classic
            one-page: true
            job: 目标岗位
            ---

            # 你的姓名

            目标岗位 · 几年经验 · 所在城市 · 手机号 · 邮箱 · [个人主页](https://)

            ## 工作经历

            ### 公司名称 · 职位 | 2022.03 - 至今

            - 先写做了什么，再写结果，尽量带数字，例如：把首屏时间从 4.2 秒降到 1.6 秒
            - 每条只讲一件事，最重要的放在最前面
            - 写你自己的贡献，少写“参与”“协助”

            ### 上一家公司 · 职位 | 2019.07 - 2022.02

            - 按时间倒序排列，越近的写得越详细

            ## 项目经历

            ### 项目名称 · 你的角色 | 2023.05 - 2023.11

            - 一句话说明项目解决什么问题、有多少人在用
            - 你负责的部分、用到的关键方法和最后的效果

            ## 专业技能

            - **类别一**：和目标岗位最相关的技能放在最前面
            - **类别二**：只写能在面试中展开讲的

            ## 教育经历

            ### 学校名称 · 专业 · 学历 | 2015.09 - 2019.06

            """
        case .graduate:
            return """
            ---
            resume: modern
            one-page: true
            job: 目标岗位
            ---

            # 你的姓名

            目标岗位 · 2027 届 · 所在城市 · 手机号 · 邮箱 · [个人主页](https://)

            ## 教育经历

            ### 学校名称 · 专业 · 学历 | 2023.09 - 2027.06

            - 成绩排名、和岗位相关的主修课程（排名靠前再写）

            ## 实习经历

            ### 公司名称 · 实习岗位 | 2026.06 - 2026.09

            - 写清楚你独立负责的部分，以及交付后的结果
            - 尽量带数字，例如：整理 2000 条反馈，归纳出 5 类问题

            ## 项目经历

            ### 项目或比赛名称 · 你的角色 | 2025.10 - 2026.03

            - 背景一句话，重点写你怎么做、做到什么程度
            - 有作品或代码的，附上链接

            ## 校园经历与奖项

            - 奖项名称、级别和获奖时间，只写最有分量的几项

            ## 专业技能

            - **类别一**：和目标岗位最相关的技能放在最前面
            - **语言**：英语六级，可以写明能胜任的场景

            """
        }
    }
}
