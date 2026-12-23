import AppKit
import CoreText

/// 字体文件里的各个字面。只在本进程里按文件读取，不安装也不注册
struct FontFile: @unchecked Sendable {
    struct Face: Identifiable, @unchecked Sendable {
        let id: Int
        let font: CTFont
        let name: String
        let style: String
        var glyphCount: Int { CTFontGetGlyphCount(font) }
        // 可变字体能有几百个样式，逐个取全部信息要几秒，只在选中时取
        var weight: Int { Self.weight(font) }
        var version: String { Self.text(font, kCTFontVersionNameKey) }
        var copyright: String { Self.text(font, kCTFontCopyrightNameKey) }
    }

    let faces: [Face]

    static func open(_ url: URL) -> FontFile? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else { return nil }
        let faces = descriptors.enumerated().map { Face($1, id: $0) }.filter { $0.glyphCount > 0 }
        return faces.isEmpty ? nil : FontFile(faces: faces)
    }
}

extension FontFile.Face {
    init(_ descriptor: CTFontDescriptor, id: Int) {
        font = CTFontCreateWithFontDescriptor(descriptor, 36, nil)
        name = Self.text(font, kCTFontFamilyNameKey)
        style = Self.text(font, kCTFontSubFamilyNameKey)
        self.id = id
    }

    private static func text(_ font: CTFont, _ key: CFString) -> String {
        (CTFontCopyLocalizedName(font, key, nil) ?? CTFontCopyName(font, key)).map { ($0 as String).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
    }

    /// 100–900。可变字体的各个字重共用一张表，要看系统算出的字重
    private static func weight(_ font: CTFont) -> Int {
        let variable = CTFontCopyVariationAxes(font).map { CFArrayGetCount($0) > 0 } ?? false
        if !variable, let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []) as Data?, table.count > 6 {
            let value = Int(table[4]) << 8 | Int(table[5])
            if value > 0 { return value < 10 ? value * 100 : value }
        }
        let trait = (CTFontCopyTraits(font) as NSDictionary)[kCTFontWeightTrait] as? Double ?? 0
        let scale: [(Double, Int)] = [(-0.8, 100), (-0.6, 200), (-0.4, 300), (0, 400), (0.23, 500), (0.3, 600), (0.4, 700), (0.56, 800), (0.62, 900)]
        return scale.min { abs($0.0 - trait) < abs($1.0 - trait) }!.1
    }

    var weightName: String {
        let names = [100: "极细", 200: "特细", 300: "细", 400: "常规", 500: "中等", 600: "半粗", 700: "粗", 800: "特粗", 900: "黑"]
        return "字重 \(weight)" + (names[weight].map { "（\($0)）" } ?? "")
    }

    /// 字体里没有的字，系统会用别的字体代替显示
    func missing(in text: String) -> [Character] {
        var seen: Set<Character> = []
        return text.filter { character in
            guard !character.isWhitespace, seen.insert(character).inserted else { return false }
            var units = Array(String(character).utf16), glyphs = [CGGlyph](repeating: 0, count: units.count)
            _ = CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count)
            return glyphs[0] == 0
        }.map { $0 }
    }

    /// 默认的示例文字，挑字体里有的
    var sample: String {
        let candidates = ["永和九年，岁在癸丑，暮春之初。\nAaBbCc 0123456789", "The quick brown fox jumps over the lazy dog.\n0123456789", "😀🎉🍎🚀🐼🌈"]
        if let text = candidates.first(where: { missing(in: $0).count <= 2 }) { return text }
        if let text = CTFontCopyName(font, kCTFontSampleTextNameKey) as String?, missing(in: text).isEmpty { return text }
        return String(String.UnicodeScalarView(characters().filter { $0 > 32 }.prefix(24).compactMap(UnicodeScalar.init)))
    }

    /// 每个字形对应的字符，0 表示没有
    func characters() -> [UInt32] {
        var result = [UInt32](repeating: 0, count: glyphCount)
        let set = CTFontCopyCharacterSet(font) as CharacterSet
        for plane in UInt8(0)...16 where set.hasMember(inPlane: plane) {
            for value in UInt32(plane) << 16..<(UInt32(plane) + 1) << 16 {
                guard let scalar = UnicodeScalar(value), set.contains(scalar) else { continue }
                var units = Array(String(scalar).utf16), glyphs = [CGGlyph](repeating: 0, count: units.count)
                guard CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count), Int(glyphs[0]) < glyphCount, result[Int(glyphs[0])] == 0 else { continue }
                result[Int(glyphs[0])] = value
            }
        }
        return result
    }
}
