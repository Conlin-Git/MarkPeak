import Foundation

/// .vcf 里的名片，兼容 2.1、3.0 和 4.0
struct ContactFile: Sendable {
    struct Card: Identifiable, Sendable {
        var id = 0
        var name = ""
        var company = ""
        var jobTitle = ""
        /// 头像的 Base64，显示到这张名片时才解码
        var photo: Data?
        var phones: [(label: String, value: String)] = []
        var emails: [(label: String, value: String)] = []
        var addresses: [(label: String, value: String)] = []
    }

    var cards: [Card] = []

    static func open(_ url: URL) -> ContactFile? { (try? Data(contentsOf: url)).flatMap(ContactFile.init) }

    init?(_ data: Data) {
        var current: [ContentLine]?, depth = 0
        for line in ContentLine.parse(data) {
            switch (line.name, line.raw.utf8.count < 20 ? line.raw.uppercased().trimmingCharacters(in: .whitespaces) : "") {
            case ("BEGIN", "VCARD"):
                depth += 1
                if depth == 1 { current = [] }
            case ("END", "VCARD"):
                depth -= 1
                if depth == 0, let lines = current {
                    var card = Self.card(lines)
                    card.id = cards.count
                    cards.append(card)
                    current = nil
                }
            // 2.1 的 AGENT 里可以再套一张名片，不算进来
            default: if depth == 1 { current?.append(line) }
            }
        }
        guard !cards.isEmpty else { return nil }
    }

    private static func card(_ lines: [ContentLine]) -> Card {
        func line(_ name: String) -> ContentLine? { lines.first { $0.name == name && !$0.raw.isEmpty } }
        var card = Card()
        let name = line("N")?.parts() ?? []
        card.name = line("FN")?.text.trimmingCharacters(in: .whitespaces) ?? ""
        if card.name.isEmpty, !name.isEmpty {
            // 姓;名;中间名;前缀;后缀。中文姓名连写，西文按「前缀 名 中间名 姓 后缀」
            let parts = name + Array(repeating: "", count: max(0, 5 - name.count))
            let chinese = (parts[0] + parts[1]).unicodeScalars.contains { $0.properties.isIdeographic }
            card.name = (chinese ? [parts[3], parts[0], parts[2], parts[1], parts[4]] : [parts[3], parts[1], parts[2], parts[0], parts[4]]).filter { !$0.isEmpty }.joined(separator: chinese ? "" : " ")
        }
        card.company = line("ORG")?.parts().filter { !$0.isEmpty }.joined(separator: " · ") ?? ""
        card.jobTitle = line("TITLE")?.text ?? ""
        if card.name.isEmpty { (card.name, card.company) = (card.company, "") }

        func items(_ name: String, _ value: (ContentLine) -> String) -> [(label: String, value: String)] {
            lines.filter { $0.name == name }.map { (label($0, in: lines), value($0)) }.filter { !$0.1.isEmpty }
        }
        card.phones = items("TEL") { $0.text.replacingOccurrences(of: "tel:", with: "", options: [.caseInsensitive, .anchored]) }
        card.emails = items("EMAIL") { $0.text }
        card.addresses = items("ADR") { line in
            // 信箱;门牌补充;街道;城市;省;邮编;国家
            var parts = line.parts().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            parts += Array(repeating: "", count: max(0, 7 - parts.count))
            let chinese = parts.joined().unicodeScalars.contains { $0.properties.isIdeographic }
            guard chinese else { return [parts[0], parts[2], parts[1], [parts[3], parts[4], parts[5]].filter { !$0.isEmpty }.joined(separator: ", "), parts[6]].filter { !$0.isEmpty }.joined(separator: "\n") }
            let place = [parts[6], parts[4], parts[3] == parts[4] ? "" : parts[3], parts[2], parts[1]].filter { !$0.isEmpty }.joined(separator: " ")
            return [place, parts[0], parts[5].isEmpty ? "" : "邮编 \(parts[5])"].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        // 只用内嵌的头像，写成网址的不联网去取
        if let photo = line("PHOTO") {
            if photo.raw.lowercased().hasPrefix("data:"), let comma = photo.raw.firstIndex(of: ",") {
                card.photo = Data(photo.raw[comma...].utf8)
            } else if let encoding = photo.params["ENCODING"]?.first?.uppercased(), encoding == "B" || encoding == "BASE64" {
                card.photo = Data(photo.raw.utf8)
            }
        }
        return card
    }

    private static func label(_ line: ContentLine, in lines: [ContentLine]) -> String {
        let kind = ["TEL": "电话", "EMAIL": "邮箱", "ADR": "地址"][line.name] ?? ""
        // 苹果通讯录的自定义标签写在同组的另一行，内置的带 _$!< >!$_
        if let group = line.group, let custom = lines.first(where: { $0.group == group && $0.name == "X-ABLABEL" })?.text {
            let name = custom.replacingOccurrences(of: "_$!<", with: "").replacingOccurrences(of: ">!$_", with: "")
            guard let known = translate(name.uppercased()) else { return name }
            return ["WORK", "HOME", "OTHER", "SCHOOL"].contains(name.uppercased()) ? known + kind : known
        }
        let types = (line.params["TYPE"] ?? []).flatMap { $0.uppercased().split(separator: ",").map(String.init) }
        if types.contains("FAX") { return types.contains("HOME") ? "住宅传真" : types.contains("WORK") ? "工作传真" : "传真" }
        if types.contains("CELL"), types.contains("WORK") { return "工作手机" }
        for type in ["CELL", "IPHONE", "MAIN", "PAGER"] where types.contains(type) { return translate(type)! }
        return (["WORK", "HOME"].first(where: types.contains).flatMap(translate) ?? "") + kind
    }

    private static func translate(_ type: String) -> String? {
        ["CELL": "手机", "MOBILE": "手机", "IPHONE": "iPhone", "WORK": "工作", "HOME": "住宅", "MAIN": "总机", "PAGER": "寻呼机", "OTHER": "其他", "WORKFAX": "工作传真", "HOMEFAX": "住宅传真", "SCHOOL": "学校"][type]
    }
}
