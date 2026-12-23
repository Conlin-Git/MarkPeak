import SwiftUI

struct FontViewer: View {
    let file: FontFile
    @State private var selected = 0
    @State private var sample = ""
    @State private var size = 40.0

    private var face: FontFile.Face { file.faces[selected] }

    var body: some View {
        VStack(spacing: 0) {
            ViewerBar {
                if file.faces.count > 1 {
                    Picker("字体样式", selection: $selected) {
                        ForEach(file.faces.indices, id: \.self) { Text("\(file.faces[$0].name) \(file.faces[$0].style)").tag($0) }
                    }
                    .labelsHidden().fixedSize().controlSize(.small).hint("这个文件里的其他样式")
                    ViewerSeparator()
                }
                Text("字号").font(.system(size: 12)).foregroundStyle(.secondary)
                Slider(value: $size, in: 10...160).frame(width: 160).controlSize(.small).padding(.horizontal, 6).hint("调整示例文字的字号")
                Text("\(Int(size))").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).frame(width: 28, alignment: .leading)
            }
            let version = face.version, copyright = face.copyright
            VStack(alignment: .leading, spacing: 4) {
                Text("\(face.name) \(face.style)").font(.system(size: 17, weight: .semibold))
                Text([face.weightName, "\(face.glyphCount.formatted()) 个字形", version].filter { !$0.isEmpty }.joined(separator: "  ·  ")).font(.system(size: 12)).foregroundStyle(.secondary)
                if !copyright.isEmpty { Text(copyright).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(2) }
            }
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 12)
            TextEditor(text: $sample)
                .font(Font(CTFontCreateCopyWithAttributes(face.font, size, nil, nil)))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 11).padding(.vertical, 8)
                .frame(height: 190)
            let missing = face.missing(in: sample)
            if !missing.isEmpty {
                Text("这个字体没有「\(missing.prefix(12).map(String.init).joined(separator: " "))」\(missing.count > 12 ? "等 \(missing.count) 个字" : "")，显示的是系统字体")
                    .font(.system(size: 11)).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)
            }
            Divider()
            GlyphGrid(face: face)
        }
        .background(Color(nsColor: .markpeakPaper))
        .onAppear { if sample.isEmpty { sample = face.sample } }
    }
}
