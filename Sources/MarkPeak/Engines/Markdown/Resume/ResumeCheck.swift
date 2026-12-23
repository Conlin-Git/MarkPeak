import Foundation

/// 投递前检查。规则都是确定性的，不联网；能机械修正的给出替换内容
struct ResumeIssue: Identifiable, Equatable {
    enum Level: Int { case problem, advice }
    struct Fix: Equatable {
        let from: String
        let to: String
    }

    let level: Level
    /// 从 0 开始的源码行，nil 表示和整份简历有关
    let line: Int?
    let message: String
    var fix: Fix?

    var id: String { "\(line ?? -1)|\(message)" }
}

enum ResumeCheck {
    static let email = #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#
    static let phone = #"(?<!\d)(?:\+?86[ -]?)?1[3-9]\d(?:[ -]?\d{4}){2}(?!\d)|\+\d{1,3}[ -]?\(?\d{2,4}\)?(?:[ -]?\d{3,4}){2}"#

    /// 官方写法。大小写不同才提示，GitHub 链接和邮箱不检查
    static let names = ["GitHub", "GitLab", "JavaScript", "TypeScript", "Node.js", "Vue", "React", "Angular", "Webpack", "MySQL", "PostgreSQL", "MongoDB", "Redis", "SQLite",
                        "Kubernetes", "Docker", "Linux", "Python", "Java", "Golang", "Swift", "Kotlin", "jQuery", "GraphQL", "WebGL", "WebSocket", "Nginx", "HTML", "CSS", "SQL",
                        "iOS", "macOS", "Android", "Photoshop", "Figma", "Excel", "PowerPoint", "Spring Boot", "MyBatis", "RabbitMQ", "Kafka", "Elasticsearch", "TensorFlow", "PyTorch",
                        "Hadoop", "Spark", "Jenkins", "Nuxt", "Vite", "CI/CD", "API", "AWS", "npm"]

    /// 英文句子里也是普通单词的，只在含中文的行里提示
    private static let ordinary: Set<String> = ["React", "Swift", "Excel", "Spark", "Angular", "Java", "Vite"]

    struct Period: Equatable {
        let start: Int
        /// 至今为 nil
        let end: Int?
    }

    static func run(_ source: String, pages: Int = 1, photoMissing: Bool = false, today: Date = Date()) -> [ResumeIssue] {
        var issues: [ResumeIssue] = []
        let lines = source.components(separatedBy: "\n")
        let first = lines.count - FrontMatter.body(of: source).components(separatedBy: "\n").count
        let body = Array(lines.enumerated().dropFirst(first))
        let header = body.prefix { !$0.element.hasPrefix("## ") }
        let headerText = header.map(\.element).joined(separator: "\n")

        // 页头
        if !header.contains(where: { $0.element.range(of: #"^#\s+\S"#, options: .regularExpression) != nil }) {
            issues.append(ResumeIssue(level: .problem, line: nil, message: "没有写姓名。在开头加一行“# 姓名”"))
        }
        if headerText.range(of: email, options: .regularExpression) == nil { issues.append(ResumeIssue(level: .problem, line: nil, message: "页头没有找到邮箱")) }
        if headerText.range(of: phone, options: .regularExpression) == nil { issues.append(ResumeIssue(level: .problem, line: nil, message: "页头没有找到手机号")) }
        if photoMissing { issues.append(ResumeIssue(level: .problem, line: nil, message: "形象照文件不存在，请重新选择")) }
        if pages > 2 { issues.append(ResumeIssue(level: .advice, line: nil, message: "一共 \(pages) 页，建议控制在两页以内")) }

        // 模板里还没替换的内容
        let samples = ResumeTemplate.allCases.flatMap { $0.text.components(separatedBy: "\n") }.filter { $0.hasPrefix("- ") || $0.hasPrefix("### ") }.map(comparable)
        let placeholders = #"你的姓名|目标岗位|几年经验|所在城市|(?<![\p{Han}])手机号(?![\p{Han}])|公司名称|项目名称|学校名称|类别[一二]|\]\(https?://\)"#
        for (index, line) in lines.enumerated() {
            if samples.contains(comparable(line)) || line.range(of: placeholders, options: .regularExpression) != nil {
                issues.append(ResumeIssue(level: .problem, line: index, message: "模板内容还没有替换：\(excerpt(line))"))
            }
        }

        issues += dates(body, today: today)
        issues += wording(body)
        issues += content(body)
        return issues.sorted { ($0.level.rawValue, $0.line ?? -1) < ($1.level.rawValue, $1.line ?? -1) }
    }

    // MARK: 日期

    private static let month = try! NSRegularExpression(pattern: #"(?<!\d)((?:19|20)\d{2})\s*([./年-])\s*(1[0-2]|0?[1-9])(?!\d)\s*(月)?"#)
    private static let range = try! NSRegularExpression(pattern: #"(?<!\d)((?:19|20)\d{2})\s*[./年-]\s*(1[0-2]|0?[1-9])(?!\d)月?\s*(?:-|–|—|~|～|至|到)+\s*(?:((?:19|20)\d{2})\s*[./年-]\s*(1[0-2]|0?[1-9])(?!\d)月?|至今|现在|今|[Pp]resent|[Nn]ow)"#)

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> [[String?]] {
        regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map { match in
            (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? nil : (text as NSString).substring(with: match.range(at: $0)) }
        }
    }

    static func period(in text: String) -> Period? {
        guard let found = matches(range, text).first, let year = found[1].flatMap(Int.init), let month = found[2].flatMap(Int.init) else { return nil }
        return Period(start: year * 12 + month, end: found[3].flatMap(Int.init).map { $0 * 12 + (found[4].flatMap(Int.init) ?? 1) })
    }

    private static func dates(_ body: [(offset: Int, element: String)], today: Date) -> [ResumeIssue] {
        var issues: [ResumeIssue] = []
        struct Date { let line: Int, text: String, year: String, month: String, separator: String }
        var found: [Date] = []
        for (index, line) in body where line.hasPrefix("#") {
            for item in matches(month, line) { found.append(Date(line: index, text: item[0]!.trimmingCharacters(in: .whitespaces), year: item[1]!, month: item[3]!, separator: item[2]!)) }
        }
        // 以出现最多的写法为准
        let separators = Dictionary(grouping: found, by: \.separator).mapValues(\.count)
        if let main = separators.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key {
            for date in found where date.separator != main || (main != "年" && date.month.count == 1) {
                let two = date.month.count == 1 ? "0" + date.month : date.month
                let wanted = main == "年" ? "\(date.year)年\(Int(date.month)!)月" : date.year + main + two
                guard wanted != date.text else { continue }
                issues.append(ResumeIssue(level: .problem, line: date.line, message: "日期写法不统一：\(date.text) → \(wanted)", fix: .init(from: date.text, to: wanted)))
            }
        }
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: today)
        let now = parts.year! * 12 + parts.month!
        var previous: (section: Int, start: Int)?
        var section = 0
        for (index, line) in body {
            if line.hasPrefix("## ") { section = index }
            guard line.hasPrefix("### "), let period = period(in: line) else { continue }
            if let end = period.end, end < period.start { issues.append(ResumeIssue(level: .problem, line: index, message: "结束时间早于开始时间：\(excerpt(line))")) }
            if period.start > now { issues.append(ResumeIssue(level: .problem, line: index, message: "开始时间还没到：\(excerpt(line))")) }
            if let previous, previous.section == section, period.start > previous.start {
                issues.append(ResumeIssue(level: .advice, line: index, message: "这段经历比上一段更近，建议按时间倒序排列"))
            }
            previous = (section, period.start)
        }
        return issues
    }

    // MARK: 用词

    private static func wording(_ body: [(offset: Int, element: String)]) -> [ResumeIssue] {
        var issues: [ResumeIssue] = []
        for (index, line) in body {
            let hidden = masked(line)
            let chinese = line.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            for name in names where chinese || !ordinary.contains(name) {
                guard let found = hidden.range(of: pattern(for: name), options: [.regularExpression, .caseInsensitive]) else { continue }
                let written = String(hidden[found])
                if written != name { issues.append(ResumeIssue(level: .problem, line: index, message: "写法不规范：\(written) → \(name)", fix: .init(from: written, to: name))) }
            }
        }
        return issues
    }

    /// 前后都不是同一个词的一部分，如 rapid、swiftui、html5 里的不算
    private static func pattern(for name: String) -> String {
        #"(?<![A-Za-z0-9.+#/_-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z0-9+#/_-]|\.[A-Za-z])"#
    }

    /// 网址、邮箱、行内代码和链接地址里的写法不能改：换成等长的空格，位置不变
    private static let untouchable = try! NSRegularExpression(
        pattern: #"`[^`]*`|\]\([^)]*\)|https?://\S+|"# + email + #"|[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.(?:com|cn|io|dev|org|net|me)(?![A-Za-z])\S*"#)

    private static func masked(_ line: String) -> String {
        let text = NSMutableString(string: line)
        for match in untouchable.matches(in: line, range: NSRange(location: 0, length: text.length)) {
            text.replaceCharacters(in: match.range, with: String(repeating: " ", count: match.range.length))
        }
        return text as String
    }

    /// 应用机械修正。每处修正只改对应的一行
    static func applying(_ issues: [ResumeIssue], to source: String) -> String {
        var lines = source.components(separatedBy: "\n")
        for issue in issues {
            guard let fix = issue.fix, let index = issue.line, lines.indices.contains(index) else { continue }
            // 按检查时同样的边界找，不能改到别的词里面
            let pattern = names.contains(fix.to) ? pattern(for: fix.from) : #"(?<!\d)"# + NSRegularExpression.escapedPattern(for: fix.from) + #"(?!\d)"#
            let range = (masked(lines[index]) as NSString).range(of: pattern, options: .regularExpression)
            if range.location != NSNotFound { lines[index] = (lines[index] as NSString).replacingCharacters(in: range, with: fix.to) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: 内容

    private static func content(_ body: [(offset: Int, element: String)]) -> [ResumeIssue] {
        var issues: [ResumeIssue] = []
        var section = ""
        var sectionLine = 0
        var bullets = 0, numbers = 0
        func finish() {
            if section.contains("经历"), !section.contains("教育"), bullets >= 3, numbers == 0 {
                issues.append(ResumeIssue(level: .advice, line: sectionLine, message: "“\(section)”里没有数字，补上规模、时长或提升幅度会更有说服力"))
            }
        }
        for (index, line) in body {
            if line.hasPrefix("## ") {
                finish()
                (section, sectionLine, bullets, numbers) = (line.dropFirst(3).trimmingCharacters(in: .whitespaces), index, 0, 0)
            }
            guard line.range(of: #"^\s*[-*+]\s+\S"#, options: .regularExpression) != nil else { continue }
            bullets += 1
            if line.range(of: #"\d"#, options: .regularExpression) != nil { numbers += 1 }
            if TextCount.words(inMarkdown: line) > 90 { issues.append(ResumeIssue(level: .advice, line: index, message: "这一条偏长，建议拆成两条：\(excerpt(line))")) }
        }
        finish()
        return issues
    }

    /// 从导出的 PDF 里再读一遍，确认关键信息能被识别
    static func scanned(_ text: String, state: ResumeState) -> [ResumeIssue] {
        var issues: [ResumeIssue] = []
        let flat = text.filter { !$0.isWhitespace }
        if !state.name.isEmpty, !flat.contains(state.name.filter { !$0.isWhitespace }) { issues.append(ResumeIssue(level: .problem, line: nil, message: "从 PDF 里读不到姓名")) }
        if text.range(of: email, options: .regularExpression) == nil { issues.append(ResumeIssue(level: .problem, line: nil, message: "从 PDF 里读不到邮箱")) }
        if PDFTextRepair.plain(text) != text { issues.append(ResumeIssue(level: .problem, line: nil, message: "PDF 里有外形相同但编码不同的汉字，招聘系统可能搜不到")) }
        return issues
    }

    private static func comparable(_ line: String) -> String { line.trimmingCharacters(in: .whitespaces) }

    private static func excerpt(_ line: String) -> String {
        let text = line.replacingOccurrences(of: #"^\s*(?:#+|[-*+])\s*"#, with: "", options: .regularExpression)
        return text.count > 24 ? text.prefix(24) + "…" : text
    }
}
