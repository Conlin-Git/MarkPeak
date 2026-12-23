import Foundation

/// .ics 里的事件，时间和重复规则都整理成可以直接显示的中文
struct CalendarFile: Sendable {
    struct Event: Identifiable, Sendable {
        struct Person: Sendable { let name: String; let status: String? }
        var id = 0
        var title = ""
        var start: Date?
        /// 按事件所在时区写的起止时间
        var time = ""
        /// 与本机时区不同时，换算成本机时间
        var localTime: String?
        var location = ""
        var organizer = ""
        var people: [Person] = []
        var repeats: String?
        var note = ""
        /// 已取消、单次改动等
        var badge: String?
    }

    var name: String?
    var events: [Event] = []

    static func open(_ url: URL) -> CalendarFile? { (try? Data(contentsOf: url)).flatMap { CalendarFile($0) } }

    init?(_ data: Data, local: TimeZone = .current) {
        let lines = ContentLine.parse(data)
        guard lines.contains(where: { $0.name == "BEGIN" && $0.raw.uppercased() == "VCALENDAR" }) else { return nil }
        let zones = Zones(lines)
        name = lines.first { $0.name == "X-WR-CALNAME" }?.text
        let cancelled = lines.contains { $0.name == "METHOD" && $0.raw.uppercased() == "CANCEL" }
        var current: [ContentLine]?, nested = 0
        for line in lines {
            switch (line.name, line.raw.uppercased()) {
            case ("BEGIN", "VEVENT"): (current, nested) = ([], 0)
            case ("END", "VEVENT"):
                if let current { events.append(Self.event(current, zones: zones, local: local, cancelled: cancelled)) }
                current = nil
            // 事件里还套着提醒，它的说明和时间不能算到事件头上
            case ("BEGIN", _): nested += 1
            case ("END", _): nested -= 1
            default: if nested == 0 { current?.append(line) }
            }
        }
        events.sort { ($0.start ?? .distantFuture) < ($1.start ?? .distantFuture) }
        for index in events.indices { events[index].id = index }
    }

    private static func event(_ lines: [ContentLine], zones: Zones, local: TimeZone, cancelled: Bool) -> Event {
        func line(_ name: String) -> ContentLine? { lines.first { $0.name == name } }
        var event = Event()
        event.title = line("SUMMARY")?.text ?? ""
        event.location = line("LOCATION")?.text ?? ""
        event.note = (line("DESCRIPTION")?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        func person(_ line: ContentLine) -> String {
            let address = line.text.replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
            let name = line.params["CN"]?.joined(separator: ",") ?? ""
            return name.isEmpty || name == address ? address : address.isEmpty ? name : "\(name) <\(address)>"
        }
        event.organizer = line("ORGANIZER").map(person) ?? ""
        event.people = lines.filter { $0.name == "ATTENDEE" }.map {
            let status = ["ACCEPTED": "已接受", "DECLINED": "已拒绝", "TENTATIVE": "待定", "NEEDS-ACTION": "未回复", "DELEGATED": "已转交"][$0.params["PARTSTAT"]?.first?.uppercased() ?? ""]
            return Event.Person(name: person($0), status: status)
        }
        if cancelled || line("STATUS")?.raw.uppercased() == "CANCELLED" { event.badge = "已取消" } else if line("RECURRENCE-ID") != nil { event.badge = "单次改动" } else if line("STATUS")?.raw.uppercased() == "TENTATIVE" { event.badge = "待定" }

        guard let first = line("DTSTART"), let start = Moment(first, zones: zones, local: local) else { return event }
        event.start = start.date
        var end = line("DTEND").flatMap { Moment($0, zones: zones, local: local) }
        if end == nil, let length = line("DURATION").flatMap({ duration($0.raw) }) { end = Moment(date: start.date + length, zone: start.zone, allDay: start.allDay, floating: start.floating) }
        event.time = Moment.span(start, end)
        if !start.allDay, !start.floating, start.zone.secondsFromGMT(for: start.date) != local.secondsFromGMT(for: start.date) || end.map({ $0.zone.secondsFromGMT(for: $0.date) != local.secondsFromGMT(for: $0.date) }) == true {
            event.localTime = Moment.span(start.moved(to: local), end?.moved(to: local))
        }
        if let rule = line("RRULE")?.raw {
            event.repeats = RecurrenceRule.describe(rule, start: start.date, zone: start.zone)
            let skipped = lines.filter { $0.name == "EXDATE" }.reduce(0) { $0 + $1.raw.split(separator: ",").count }
            if skipped > 0 { event.repeats! += "，其中 \(skipped) 次取消" }
        }
        return event
    }

    /// P1DT2H30M、-PT15M、P2W
    static func duration(_ text: String) -> TimeInterval? {
        var total = 0.0, number = ""
        for character in text.uppercased() {
            if character.isNumber { number.append(character); continue }
            if let unit = ["W": 604_800.0, "D": 86_400, "H": 3600, "M": 60, "S": 1][character] { total += (Double(number) ?? 0) * unit }
            number = ""
        }
        return text.uppercased().contains("P") ? (text.hasPrefix("-") ? -total : total) : nil
    }

    /// 一个时间点和它写明的时区
    struct Moment {
        let date: Date
        let zone: TimeZone
        let allDay: Bool
        /// 没写时区，在哪里都按当地时间算
        let floating: Bool

        init(date: Date, zone: TimeZone, allDay: Bool, floating: Bool) { (self.date, self.zone, self.allDay, self.floating) = (date, zone, allDay, floating) }

        init?(_ line: ContentLine, zones: Zones, local: TimeZone) {
            guard let fields = Self.fields(line.raw) else { return nil }
            allDay = fields.hour == nil
            let id = line.params["TZID"]?.first
            let utc = line.raw.uppercased().hasSuffix("Z")
            floating = !allDay && !utc && id == nil
            // 世界时的时间直接换成本机时间，看的人不用自己算
            zone = id.map { zones.zone($0, at: fields) ?? local } ?? local
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = utc ? TimeZone(identifier: "UTC")! : zone
            guard let date = calendar.date(from: fields) else { return nil }
            self.date = date
        }

        func moved(to zone: TimeZone) -> Moment { Moment(date: date, zone: zone, allDay: allDay, floating: floating) }

        /// 20261224 或 20261224T093000Z
        static func fields(_ text: String) -> DateComponents? {
            let digits = text.filter(\.isASCII).filter(\.isNumber).compactMap(\.wholeNumberValue)
            guard digits.count >= 8 else { return nil }
            func value(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
            var fields = DateComponents(year: value(0..<4), month: value(4..<6), day: value(6..<8))
            if digits.count >= 12 { (fields.hour, fields.minute, fields.second) = (value(8..<10), value(10..<12), digits.count >= 14 ? value(12..<14) : 0) }
            return fields
        }

        private func format(_ pattern: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "zh_CN")
            formatter.timeZone = zone
            formatter.dateFormat = pattern
            return formatter.string(from: date)
        }

        private var zoneName: String {
            let offset = zone.secondsFromGMT(for: date), minutes = abs(offset) / 60 % 60
            let gmt = "GMT" + (offset == 0 ? "" : (offset < 0 ? "-" : "+") + "\(abs(offset) / 3600)" + (minutes == 0 ? "" : String(format: ":%02d", minutes)))
            guard !zone.identifier.hasPrefix("GMT"), let name = zone.localizedName(for: zone.isDaylightSavingTime(for: date) ? .daylightSaving : .standard, locale: Locale(identifier: "zh_CN")) else { return gmt }
            return name + " " + gmt
        }

        static func span(_ start: Moment, _ end: Moment?) -> String {
            let day = "yyyy年M月d日 EEE"
            if start.allDay {
                // 全天事件的结束日期不含当天
                let last = end.map { $0.moved(to: start.zone).date.addingTimeInterval(-43_200) } ?? start.date
                let finish = Moment(date: max(last, start.date), zone: start.zone, allDay: true, floating: false).format(day)
                return start.format(day) + (finish == start.format(day) ? " 全天" : " – \(finish) 全天")
            }
            let suffix = start.floating ? "" : "（\(start.zoneName)）"
            guard let end, end.date > start.date else { return start.format(day + " HH:mm") + suffix }
            if end.zone.secondsFromGMT(for: end.date) != start.zone.secondsFromGMT(for: start.date) {
                return start.format(day + " HH:mm") + suffix + " – " + end.format(day + " HH:mm") + "（\(end.zoneName)）"
            }
            return start.format(day + " HH:mm") + " – " + end.format(start.format(day) == end.format(day) ? "HH:mm" : day + " HH:mm") + suffix
        }
    }

    /// 文件自带的时区定义。Outlook 等用的不是标准时区名，要按定义算
    struct Zones {
        private struct Rule { var onset: String; var offset: Int; var yearly: (month: Int, weekday: Int, ordinal: Int)? }
        private var rules: [String: [Rule]] = [:]

        init(_ lines: [ContentLine]) {
            var id: String?, found: [Rule] = [], rule: Rule?
            for line in lines {
                switch (line.name, line.raw.uppercased()) {
                case ("BEGIN", "VTIMEZONE"): (id, found) = (nil, [])
                case ("END", "VTIMEZONE"): if let id { rules[id] = found }
                case ("BEGIN", "STANDARD"), ("BEGIN", "DAYLIGHT"): rule = Rule(onset: "", offset: 0)
                case ("END", "STANDARD"), ("END", "DAYLIGHT"):
                    if let rule { found.append(rule) }
                    rule = nil
                case ("TZID", _): id = line.text
                case ("DTSTART", let value): rule?.onset = value
                case ("TZOFFSETTO", let value):
                    let digits = value.filter(\.isNumber).compactMap(\.wholeNumberValue)
                    if digits.count >= 4 { rule?.offset = ((digits[0] * 10 + digits[1]) * 60 + digits[2] * 10 + digits[3]) * (value.hasPrefix("-") ? -60 : 60) }
                case ("RRULE", let value):
                    let parts = RecurrenceRule.parts(value)
                    if let month = parts["BYMONTH"].flatMap(Int.init), let day = parts["BYDAY"].flatMap(RecurrenceRule.weekday) { rule?.yearly = (month, day.index, day.ordinal ?? 1) }
                default: break
                }
            }
        }

        func zone(_ id: String, at time: DateComponents) -> TimeZone? {
            // 「/mozilla.org/20050126_1/Asia/Shanghai」这种带前缀的取最后两段
            if let zone = TimeZone(identifier: id) ?? TimeZone(identifier: id.split(separator: "/").suffix(2).joined(separator: "/")) { return zone }
            guard let rules = rules[id], let first = rules.first else { return nil }
            // 取这个时间之前最近一次生效的那条
            let latest = rules.compactMap { rule in Self.onset(rule, before: time).map { ($0, rule.offset) } }.max { $0.0 < $1.0 }
            return TimeZone(secondsFromGMT: latest?.1 ?? first.offset)
        }

        private static func onset(_ rule: Rule, before time: DateComponents) -> Date? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            guard let start = Moment.fields(rule.onset), let first = calendar.date(from: start), let target = calendar.date(from: time) else { return nil }
            guard let yearly = rule.yearly, let year = time.year else { return first <= target ? first : nil }
            for year in [year, year - 1] {
                let fields = DateComponents(year: year, month: yearly.month, hour: start.hour, minute: start.minute, weekday: yearly.weekday + 1, weekdayOrdinal: yearly.ordinal)
                if let date = calendar.date(from: fields), date <= target { return date }
            }
            return nil
        }
    }
}

/// 重复规则的中文说明
enum RecurrenceRule {
    private static let days = ["日", "一", "二", "三", "四", "五", "六"]

    static func parts(_ rule: String) -> [String: String] {
        rule.uppercased().split(separator: ";").reduce(into: [:]) { result, item in
            let pair = item.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
    }

    /// MO、2TU、-1FR
    static func weekday(_ text: String) -> (index: Int, ordinal: Int?)? {
        guard let index = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"].firstIndex(of: String(text.suffix(2))) else { return nil }
        return (index, Int(text.dropLast(2)))
    }

    static func describe(_ rule: String, start: Date, zone: TimeZone) -> String {
        let parts = parts(rule)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let first = calendar.dateComponents([.month, .day, .weekday], from: start)
        let interval = parts["INTERVAL"].flatMap(Int.init) ?? 1
        let numbers = { (key: String) in (parts[key] ?? "").split(separator: ",").compactMap { Int($0) } }
        let months = numbers("BYMONTH"), monthDays = numbers("BYMONTHDAY"), weekdays = (parts["BYDAY"] ?? "").split(separator: ",").compactMap { weekday(String($0)) }

        func ordinal(_ number: Int) -> String { number == -1 ? "最后一个" : number < 0 ? "倒数第 \(-number) 个" : "第 \(number) 个" }
        func names(_ list: [(index: Int, ordinal: Int?)]) -> String {
            let set = Set(list.map(\.index))
            if set == [1, 2, 3, 4, 5] { return "周一至周五" }
            if set.count == 7 { return "每一天" }
            return list.sorted { ($0.index + 6) % 7 < ($1.index + 6) % 7 }.map { "周" + days[$0.index] }.joined(separator: "、")
        }
        /// 一个月里的哪一天
        func inMonth() -> String? {
            if !monthDays.isEmpty { return monthDays.map { $0 == -1 ? "最后一天" : $0 < 0 ? "倒数第 \(-$0) 天" : "\($0) 日" }.joined(separator: "、") }
            guard !weekdays.isEmpty else { return nil }
            if let position = numbers("BYSETPOS").first {
                return Set(weekdays.map(\.index)) == [1, 2, 3, 4, 5] ? "\(ordinal(position))工作日（周一至周五）" : "\(names(weekdays))中的\(ordinal(position))"
            }
            guard weekdays.contains(where: { $0.ordinal != nil }) else { return "每个\(names(weekdays))" }
            return weekdays.map { ordinal($0.ordinal ?? 1) + "周" + days[$0.index] }.joined(separator: "、")
        }

        func spaced(_ text: String) -> String { text.first?.isNumber == true ? " " + text : text }

        var text: String
        switch parts["FREQ"] {
        case "DAILY":
            text = interval == 1 ? "每天" : "每 \(interval) 天"
            if !weekdays.isEmpty { text = interval == 1 ? "每\(names(weekdays))" : text + "（只在\(names(weekdays))）" }
        case "WEEKLY":
            let list = weekdays.isEmpty ? "周" + days[(first.weekday ?? 1) - 1] : names(weekdays)
            text = interval == 1 ? (list == "每一天" ? "每天" : "每\(list)") : "每 \(interval) 周的\(list)"
        case "MONTHLY":
            text = (interval == 1 ? "每月" : "每 \(interval) 个月的") + spaced(inMonth() ?? "\(first.day ?? 1) 日")
        case "YEARLY":
            let month = months.isEmpty ? "\(first.month ?? 1) 月" : months.map { "\($0) 月" }.joined(separator: "、")
            text = (interval == 1 ? "每年 " : "每 \(interval) 年的 ") + month + spaced(inMonth() ?? "\(first.day ?? 1) 日")
        case "HOURLY": text = interval == 1 ? "每小时" : "每 \(interval) 小时"
        case "MINUTELY": text = interval == 1 ? "每分钟" : "每 \(interval) 分钟"
        default: return rule
        }
        if parts["FREQ"] != "YEARLY", !months.isEmpty { text += "，只在 " + months.map { "\($0) 月" }.joined(separator: "、") }
        if let count = parts["COUNT"] { text += "，共 \(count) 次" }
        if let until = parts["UNTIL"], let fields = CalendarFile.Moment.fields(until) {
            // 截止时间常写成世界时，换到事件时区后日期可能不同
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = until.hasSuffix("Z") ? TimeZone(identifier: "UTC")! : zone
            let day = utc.date(from: fields).map { calendar.dateComponents([.year, .month, .day], from: $0) } ?? fields
            text += "，到 \(day.year!)年\(day.month!)月\(day.day!)日为止"
        }
        return text
    }
}
