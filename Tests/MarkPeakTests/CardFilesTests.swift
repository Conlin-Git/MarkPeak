import XCTest
@testable import MarkPeak

/// 邮件、日程、名片和字体的解析
final class CardFilesTests: XCTestCase {
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!
    private func gb(_ text: String) -> Data { text.data(using: EditableTextDocument.chinese)! }
    private func hex(_ data: Data) -> String { data.map { String(format: "=%02X", $0) }.joined() }

    // MARK: 邮件

    func testEncodedWords() {
        XCTAssertEqual(MIMEText.words("=?UTF-8?B?5L2g5aW9?= world"), "你好 world")
        XCTAssertEqual(MIMEText.words("=?gb2312?Q?\(hex(gb("季度报告")))?= =?GB2312?B?\(gb("（终稿）").base64EncodedString())?="), "季度报告（终稿）")
        // 一个汉字被拆到两段里
        let bytes = Data("会议".utf8)
        XCTAssertEqual(MIMEText.words("=?utf-8?B?\(bytes.prefix(2).base64EncodedString())?=\t=?utf-8?B?\(bytes.dropFirst(2).base64EncodedString())?="), "会议")
        XCTAssertEqual(MIMEText.words("=?UTF-8?Q?a_b=5F?= 普通"), "a b_ 普通")
        XCTAssertEqual(MIMEText.words("没有编码 =? 残缺"), "没有编码 =? 残缺")
    }

    func testTransferEncodings() {
        XCTAssertEqual(MIMEText.quotedPrintable(Data("a=3Db=\r\nc= \nd=zz".utf8)), Data("a=bcd=zz".utf8))
        XCTAssertEqual(MIMEText.base64(Data("5L2g\r\n5aW9ISE".utf8)), Data("你好!!".utf8))
        XCTAssertEqual(MIMEText.string(gb("没有声明编码")), "没有声明编码")
        XCTAssertEqual(MIMEText.string(gb("镕"), charset: "gb2312"), "镕") // GBK 才有的字，常被标成 gb2312
        XCTAssertTrue(MIMEText.string(Data("好".utf8) + [0xFF] + Data("坏".utf8), charset: "utf-8").hasPrefix("好"))
    }

    private var mail: Data {
        var data = Data("""
        From: "=?gb18030?B?\(gb("张三, 财务").base64EncodedString())?=" <zhang@example.com>\r
        To: a@example.com, =?UTF-8?B?5p2O5Zub?= <li@example.com>\r
        Subject: =?UTF-8?B?\(Data("年度合同与".utf8).base64EncodedString())?=\r
         =?UTF-8?B?\(Data("附件".utf8).base64EncodedString())?=\r
        Date: Wed, 23 Dec 2026 10:05:00 +0800 (CST)\r
        MIME-Version: 1.0\r
        Content-Type: multipart/mixed; boundary="outer"\r
        \r
        前言不显示\r
        --outer\r
        Content-Type: multipart/related; boundary=outer-2\r
        \r
        --outer-2\r
        Content-Type: multipart/alternative; boundary=alt\r
        \r
        --alt\r
        Content-Type: text/plain; charset=gb2312\r
        Content-Transfer-Encoding: quoted-printable\r
        \r
        \(hex(gb("纯文本正文")))\r
        --alt\r
        Content-Type: text/html; charset=utf-8\r
        Content-Transfer-Encoding: base64\r
        \r
        \(Data("<html><head></head><body><b>网页正文</b><img src=\"cid:logo@x\"><img src='https://track.example.com/p.png'></body></html>".utf8).base64EncodedString())\r
        --alt--\r
        --outer-2\r
        Content-Type: image/png\r
        Content-ID: <logo@x>\r
        Content-Transfer-Encoding: base64\r
        \r
        iVBORw0KGgo=\r
        --outer-2--\r
        --outer\r
        Content-Type: application/pdf; name="x.pdf"\r
        Content-Disposition: attachment; filename*0*=UTF-8''%E5%90%88%E5%90%8C; filename*1*=%20v2.pdf\r
        Content-Transfer-Encoding: base64\r
        \r
        JVBERi0=\r
        --outer\r
        Content-Type: message/rfc822\r
        \r
        Subject: =?utf-8?B?\(Data("转发的信".utf8).base64EncodedString())?=\r
        From: b@example.com\r
        \r
        内层\r
        --outer--\r

        """.utf8)
        data += Data("结尾不显示".utf8)
        return data
    }

    func testMultipartMail() throws {
        let mail = try XCTUnwrap(MailMessage(mail))
        XCTAssertEqual(mail.subject, "年度合同与附件")
        XCTAssertEqual(mail.from, "张三, 财务 <zhang@example.com>")
        XCTAssertEqual(mail.to, "a@example.com，李四 <li@example.com>")
        XCTAssertTrue(mail.date.contains("2026年12月23日"), mail.date)
        XCTAssertEqual(mail.text, "纯文本正文")
        let html = try XCTUnwrap(mail.html)
        XCTAssertTrue(html.contains("网页正文") && html.contains("src=\"cid/0\"") && !html.contains("cid:"))
        XCTAssertTrue(mail.hasRemoteImages)
        XCTAssertEqual(mail.images[0]?.decoded, Data([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]))
        XCTAssertEqual(mail.attachments.map(\.name), ["合同 v2.pdf", "转发的信.eml"])
        XCTAssertEqual(mail.attachments[0].part.decoded, Data("%PDF-".utf8))
        XCTAssertEqual(MailMessage(mail.attachments[1].part.decoded)?.text, "内层")
    }

    /// 附件放进带进程号的临时目录，关闭预览或不再使用时删除，写不进去时不留空目录
    func testAttachmentPreviewCleansUp() throws {
        let mail = try XCTUnwrap(MailMessage(mail)), source = FileManager.default.temporaryDirectory.appendingPathComponent("anypeak-mail-\(UUID().uuidString).eml")
        try self.mail.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        func folders() -> Set<String> { Set(((try? FileManager.default.contentsOfDirectory(atPath: ArchiveCache.base.path)) ?? []).filter { $0.hasPrefix("\(getpid())-") }) }
        let before = folders()
        var preview: AttachmentPreview? = try AttachmentPreview(mail.attachments[0], from: source)
        let first = try XCTUnwrap(preview?.url)
        XCTAssertEqual(first.lastPathComponent, "合同 v2.pdf")
        XCTAssertEqual(try Data(contentsOf: first), Data("%PDF-".utf8))
        XCTAssertEqual(folders().subtracting(before).count, 1)
        preview?.remove()
        XCTAssertEqual(folders(), before)
        preview = try AttachmentPreview(mail.attachments[1], from: source)
        XCTAssertEqual(folders().subtracting(before).count, 1)
        preview = nil
        XCTAssertEqual(folders(), before)
        XCTAssertThrowsError(try AttachmentPreview(mail.attachments[0], from: source.appendingPathComponent("没有")))
        XCTAssertEqual(folders(), before)
    }

    func testMailWithoutHTMLOrHeaders() throws {
        // 直接写国标汉字、没有声明编码，换行只有 LF，且被截断
        let raw = gb("Subject: 直接写的中文\nFrom: x@y.z\nContent-Type: multipart/mixed; boundary=b\n\n--b\n\n正文第一行\n第二行\n--b\nContent-Disposition: attachment; filename=\"../../evil\\.command\"\n\nabc")
        let mail = try XCTUnwrap(MailMessage(raw))
        XCTAssertEqual(mail.subject, "直接写的中文")
        XCTAssertEqual(mail.text, "正文第一行\n第二行")
        XCTAssertNil(mail.html)
        XCTAssertEqual(mail.attachments.first?.part.decoded, Data("abc".utf8))
        XCTAssertEqual(AttachmentPreview.safeName(mail.attachments[0].name), "command")
        XCTAssertNil(MailMessage(Data("随便一段文字".utf8)))
        XCTAssertEqual(AttachmentPreview.safeName("a/b\\.hidden.txt"), "hidden.txt")
        XCTAssertEqual(AttachmentPreview.safeName("///"), "附件")
        XCTAssertLessThanOrEqual(AttachmentPreview.safeName(String(repeating: "很长", count: 200) + ".pdf").utf8.count, 200)
    }

    // MARK: 日程

    private func event(_ body: String, extra: String = "", local: TimeZone? = nil) throws -> CalendarFile.Event {
        let text = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n\(extra)BEGIN:VEVENT\r\n\(body.replacingOccurrences(of: "\n", with: "\r\n"))\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        return try XCTUnwrap(CalendarFile(Data(text.utf8), local: local ?? shanghai)?.events.first)
    }

    func testEventDetails() throws {
        let event = try event("""
        SUMMARY:产品评审\\, 第二轮
        DTSTART;TZID=Asia/Shanghai:20261224T140000
        DTEND;TZID=Asia/Shanghai:20261224T153000
        LOCATION:上海\\; 三楼
        ORGANIZER;CN="李, 四":mailto:li@example.com
        ATTENDEE;CN=王五;PARTSTAT=ACCEPTED;ROLE=REQ-PARTICIPANT:mailto:wang@example.com
        ATTENDEE;PARTSTAT=NEEDS-ACTION:mailto:zhao@example.com
        DESCRIPTION:第一行\\n第二行很长很长被折
         断了
        BEGIN:VALARM
        DESCRIPTION:提醒
        TRIGGER:-PT15M
        END:VALARM
        """)
        XCTAssertEqual(event.title, "产品评审, 第二轮")
        XCTAssertEqual(event.time, "2026年12月24日 周四 14:00 – 15:30（中国标准时间 GMT+8）")
        XCTAssertNil(event.localTime)
        XCTAssertEqual(event.location, "上海; 三楼")
        XCTAssertEqual(event.organizer, "李, 四 <li@example.com>")
        XCTAssertEqual(event.people.map(\.name), ["王五 <wang@example.com>", "zhao@example.com"])
        XCTAssertEqual(event.people.map(\.status), ["已接受", "未回复"])
        XCTAssertEqual(event.note, "第一行\n第二行很长很长被折断了")
    }

    func testEventTimes() throws {
        XCTAssertEqual(try event("DTSTART;VALUE=DATE:20270101\nDTEND;VALUE=DATE:20270102").time, "2027年1月1日 周五 全天")
        XCTAssertEqual(try event("DTSTART;VALUE=DATE:20270101\nDTEND;VALUE=DATE:20270104").time, "2027年1月1日 周五 – 2027年1月3日 周日 全天")
        XCTAssertEqual(try event("DTSTART:20261224T060000Z\nDURATION:PT1H30M").time, "2026年12月24日 周四 14:00 – 15:30（中国标准时间 GMT+8）")
        XCTAssertEqual(try event("DTSTART:20261224T090000").time, "2026年12月24日 周四 09:00")
        // 夏令时的外地时间，另外换算成本机时间
        let summer = try event("DTSTART;TZID=America/New_York:20260701T200000\nDTEND;TZID=America/New_York:20260701T210000")
        XCTAssertEqual(summer.time, "2026年7月1日 周三 20:00 – 21:00（北美东部夏令时间 GMT-4）")
        XCTAssertEqual(summer.localTime, "2026年7月2日 周四 08:00 – 09:00（中国标准时间 GMT+8）")
        XCTAssertEqual(CalendarFile.duration("-P1DT2H"), -93600)
    }

    /// Outlook 用自己的时区名，按文件里的定义算
    func testCustomTimeZone() throws {
        let zone = """
        BEGIN:VTIMEZONE\r
        TZID:Pacific Time (custom)\r
        BEGIN:STANDARD\r
        DTSTART:16010101T020000\r
        TZOFFSETFROM:-0700\r
        TZOFFSETTO:-0800\r
        RRULE:FREQ=YEARLY;BYDAY=1SU;BYMONTH=11\r
        END:STANDARD\r
        BEGIN:DAYLIGHT\r
        DTSTART:16010101T020000\r
        TZOFFSETFROM:-0800\r
        TZOFFSETTO:-0700\r
        RRULE:FREQ=YEARLY;BYDAY=2SU;BYMONTH=3\r
        END:DAYLIGHT\r
        END:VTIMEZONE\r

        """
        for (day, local) in [("20260315", "2026年3月16日 周一 00:00"), ("20260301", "2026年3月2日 周一 01:00"), ("20261101", "2026年11月2日 周一 01:00"), ("20261031", "2026年11月1日 周日 00:00"), ("20270105", "2027年1月6日 周三 01:00")] {
            let event = try event("DTSTART;TZID=Pacific Time (custom):\(day)T090000", extra: zone)
            XCTAssertEqual(event.localTime?.hasPrefix(local), true, "\(day) \(event.localTime ?? "-")")
        }
        XCTAssertEqual(try event("DTSTART;TZID=/mozilla.org/20050126_1/Asia/Tokyo:20261224T090000").localTime?.contains("08:00"), true)
    }

    func testRecurrence() {
        let start = ISO8601DateFormatter().date(from: "2026-12-23T02:00:00Z")! // 周三
        let cases = [
            "FREQ=DAILY": "每天",
            "FREQ=DAILY;INTERVAL=3;COUNT=5": "每 3 天，共 5 次",
            "FREQ=WEEKLY": "每周三",
            "FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR": "每周一至周五",
            "FREQ=WEEKLY;INTERVAL=2;BYDAY=WE,MO;UNTIL=20270131T160000Z": "每 2 周的周一、周三，到 2027年2月1日为止",
            "FREQ=MONTHLY": "每月 23 日",
            "FREQ=MONTHLY;BYMONTHDAY=15,-1": "每月 15 日、最后一天",
            "FREQ=MONTHLY;BYDAY=2TU": "每月第 2 个周二",
            "FREQ=MONTHLY;INTERVAL=3;BYDAY=-1FR": "每 3 个月的最后一个周五",
            "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1": "每月最后一个工作日（周一至周五）",
            "FREQ=YEARLY": "每年 12 月 23 日",
            "FREQ=YEARLY;BYMONTH=11;BYDAY=4TH": "每年 11 月第 4 个周四",
        ]
        for (rule, text) in cases { XCTAssertEqual(RecurrenceRule.describe(rule, start: start, zone: shanghai), text, rule) }
        XCTAssertEqual(try event("DTSTART:20261223T020000Z\nRRULE:FREQ=DAILY\nEXDATE:20261224T020000Z,20261225T020000Z").repeats, "每天，其中 2 次取消")
        XCTAssertEqual(try event("STATUS:CANCELLED\nDTSTART:20261223T020000Z").badge, "已取消")
    }

    /// 有的软件会从一个汉字的字节中间折行
    func testFoldInsideCharacter() throws {
        let title = Data("SUMMARY:折行".utf8)
        let data = Data("BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\n".utf8) + title.dropLast(2) + Data("\r\n ".utf8) + title.suffix(2) + Data("\r\nEND:VEVENT\r\nEND:VCALENDAR".utf8)
        XCTAssertEqual(CalendarFile(data)?.events.first?.title, "折行")
        XCTAssertNil(CalendarFile(Data("不是日程".utf8)))
    }

    // MARK: 名片

    func testVCard21() throws {
        let address = hex(gb("中关村大街 1 号"))
        let text = """
        BEGIN:VCARD\r
        VERSION:2.1\r
        N;CHARSET=GB2312;ENCODING=QUOTED-PRINTABLE:\(hex(gb("张")));\(hex(gb("三")));;;\r
        ORG;CHARSET=GB2312;ENCODING=QUOTED-PRINTABLE:\(hex(gb("某某公司")));\(hex(gb("研发部")))\r
        TEL;CELL;VOICE:13800138000\r
        TEL;WORK;FAX:010-12345678\r
        ADR;WORK;CHARSET=GB2312;ENCODING=QUOTED-PRINTABLE:;;\(address.prefix(24))=\r
        \(address.dropFirst(24));\(hex(gb("北京")));;100080;\(hex(gb("中国")))\r
        PHOTO;JPEG;ENCODING=BASE64:\r
        /9j/4AAQ\r
        SkZJRg==\r
        \r
        EMAIL;INTERNET:z@example.com\r
        END:VCARD\r

        """
        let card = try XCTUnwrap(ContactFile(Data(text.utf8))?.cards.first)
        XCTAssertEqual(card.name, "张三")
        XCTAssertEqual(card.company, "某某公司 · 研发部")
        XCTAssertEqual(card.phones.map(\.label), ["手机", "工作传真"])
        XCTAssertEqual(card.addresses.first?.value, "中国 北京 中关村大街 1 号\n邮编 100080")
        XCTAssertEqual(card.photo.map(MIMEText.base64), Data(base64Encoded: "/9j/4AAQSkZJRg=="))
        XCTAssertEqual(card.emails.first?.value, "z@example.com")
    }

    func testVCard30And40() throws {
        let text = "BEGIN:VCARD\r\nVERSION:3.0\r\nN:Smith;John;Q.;Dr.;\r\nORG:很长的公司名\r\n 称;\r\nTITLE:经理\r\nitem1.TEL;type=pref:123\r\nitem1.X-ABLabel:前台\r\nitem2.EMAIL;type=INTERNET:j@example.com\r\nitem2.X-ABLabel:_$!<Work>!$_\r\nADR;TYPE=HOME:;;1 Main St\\, Apt 2;Springfield;IL;62701;USA\r\nPHOTO;ENCODING=b;TYPE=JPEG:/9j/\r\n 4AAQ\r\nEND:VCARD\r\nBEGIN:VCARD\nVERSION:4.0\nFN:赵六\nTEL;VALUE=uri;TYPE=\"voice,home\":tel:+86-10-1234\nPHOTO:data:image/png;base64,iVBORw0KGgo=\nEND:VCARD\nBEGIN:VCARD\nVERSION:3.0\nORG:只有公司\nEND:VCARD"
        let cards = try XCTUnwrap(ContactFile(Data(text.utf8))).cards
        XCTAssertEqual(cards.map(\.name), ["Dr. John Q. Smith", "赵六", "只有公司"])
        XCTAssertEqual(cards[0].company, "很长的公司名称")
        XCTAssertEqual(cards[0].jobTitle, "经理")
        XCTAssertEqual(cards[0].phones.first?.label, "前台")
        XCTAssertEqual(cards[0].emails.first?.label, "工作邮箱")
        XCTAssertEqual(cards[0].addresses.first?.label, "住宅地址")
        XCTAssertEqual(cards[0].addresses.first?.value, "1 Main St, Apt 2\nSpringfield, IL, 62701\nUSA")
        XCTAssertEqual(cards[0].photo.map(MIMEText.base64)?.count, 6)
        XCTAssertEqual(cards[1].phones.first?.value, "+86-10-1234")
        XCTAssertEqual(cards[1].phones.first?.label, "住宅电话")
        XCTAssertEqual(cards[1].photo.map(MIMEText.base64)?.count, 8)
        // 整个文件是国标编码
        XCTAssertEqual(ContactFile(gb("BEGIN:VCARD\nVERSION:3.0\nFN:陈七\nEND:VCARD"))?.cards.first?.name, "陈七")
        XCTAssertNil(ContactFile(Data("BEGIN:VCARD".utf8)))
    }

    // MARK: 字体

    func testFontFaces() throws {
        let menlo = try XCTUnwrap(FontFile.open(URL(fileURLWithPath: "/System/Library/Fonts/Menlo.ttc")))
        XCTAssertEqual(menlo.faces.count, 4)
        XCTAssertEqual(Set(menlo.faces.map(\.weight)), [400, 700])
        let face = menlo.faces[0]
        XCTAssertGreaterThan(face.glyphCount, 3000)
        XCTAssertFalse(face.copyright.isEmpty)
        XCTAssertEqual(face.missing(in: "abc 中文中"), ["中", "文"])
        XCTAssertTrue(face.missing(in: face.sample).isEmpty)
        var unit = Array("A".utf16), glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(face.font, &unit, &glyph, 1)
        XCTAssertEqual(face.characters()[Int(glyph)], 65)
        XCTAssertNil(FontFile.open(URL(fileURLWithPath: "/System/Library/CoreServices/SystemVersion.plist")))
        XCTAssertTrue(FontFile.open(URL(fileURLWithPath: "/System/Library/Fonts/Hiragino Sans GB.ttc"))!.faces[0].sample.contains("永和九年"))
    }
}
