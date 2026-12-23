import MarkPeakStyle
import SwiftUI

/// 一种格式现在由谁打开
private struct DefaultAppRow: View {
    let group: DefaultApps.Group
    @ObservedObject var apps: DefaultApps
    @State private var failure: String?

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                if let failure { Text(failure).font(.system(size: 11)).foregroundStyle(.orange).lineLimit(1) } else {
                    Text(apps.owns(group) ? AppBrand.displayName : apps.current(group).map { FileManager.default.displayName(atPath: $0.path) } ?? "未设置").foregroundStyle(.secondary).lineLimit(1)
                }
                if apps.busy == group.id { ProgressView().controlSize(.small) } else if apps.canRestore(group) { Button("改回原应用") { run { try await apps.restore(group) } } } else {
                    Button("设为默认") { run { try await apps.take(group) } }.disabled(apps.owns(group))
                }
            }
        } label: {
            Text(group.title)
            Text(group.types.compactMap(\.preferredFilenameExtension).joined(separator: "、")).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        Task { do { try await work(); failure = nil } catch { failure = "没有改成" } }
    }
}

struct SettingsView: View {
    @StateObject private var apps = DefaultApps()
    @ObservedObject private var settings = ReadingSettings.shared
    @AppStorage(AppearanceMode.storageKey) private var appearance = AppearanceMode.system.rawValue
    @AppStorage(MarkdownSession.zoomKey) private var zoom = 1.0

    /// 常用中文正文字体排在前面，只列本机装了的
    private static let families = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }
    private static let suggested = ["PingFang SC", "Songti SC", "Kaiti SC", "Heiti SC", "Yuanti SC", "LXGW WenKai", "Source Han Serif SC", "New York", "Georgia", "Charter"]
        .filter(families.contains)
    private static let monospaced = families.filter { family in
        NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: 12)?.isFixedPitch == true
    }

    var body: some View {
        Form {
            Section("主题") {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(ReadingTheme.allCases) { theme in
                        ThemeCard(theme: theme, selected: settings.style.theme == theme) { settings.style.theme = theme }
                    }
                }
                .padding(.vertical, 4)
                Picker("外观", selection: Binding(get: { appearance }, set: { AppearanceMode.set(AppearanceMode(rawValue: $0) ?? .system) })) {
                    ForEach(AppearanceMode.allCases) { Text($0.title).tag($0.rawValue) }
                }
            }
            Section("排版") {
                Picker("正文字体", selection: $settings.style.bodyFont) {
                    Text("系统默认").tag("")
                    Divider()
                    ForEach(Self.suggested, id: \.self) { Text(Self.name($0)).tag($0) }
                    Divider()
                    ForEach(Self.families.filter { !Self.suggested.contains($0) }, id: \.self) { Text(Self.name($0)).tag($0) }
                }
                Picker("代码字体", selection: $settings.style.codeFont) {
                    Text("系统默认").tag("")
                    Divider()
                    ForEach(Self.monospaced, id: \.self) { Text(Self.name($0)).tag($0) }
                }
                slider("字号", $settings.style.fontSize, ReadingStyle.fontSizes, step: 1) { "\(Int($0)) px" }
                slider("行距", $settings.style.lineHeight, ReadingStyle.lineHeights, step: 0.05) { String(format: "%.2f", $0) }
                slider("正文宽度", $settings.style.width, ReadingStyle.widths, step: 20) { "\(Int($0)) px" }
                Button("恢复默认排版") {
                    var style = ReadingStyle()
                    style.theme = settings.style.theme
                    settings.style = style
                }
            }
            Section("阅读与写作") {
                Toggle("打开文稿时回到上次阅读的位置", isOn: $settings.restoresPosition)
                Toggle("在窗口底部显示字数", isOn: $settings.showsWordCount)
                Toggle("专注模式：淡化当前段落以外的内容", isOn: $settings.focusMode)
                Toggle("打字机模式：输入时光标行保持在窗口中间", isOn: $settings.typewriterMode)
            }
            Section("文稿") {
                slider("新文稿缩放", $zoom, 0.75...2, step: 0.05) { "\(Int(($0 * 100).rounded()))%" }
                LabeledContent("用 \(AppBrand.displayName) 打开 Markdown 文件") {
                    Button("设为默认") { DefaultHandler.makeDefault(showResult: true) }
                }
            }
            Section {
                ForEach(DefaultApps.groups.dropFirst()) { group in DefaultAppRow(group: group, apps: apps) }
            } header: { Text("默认打开方式") } footer: {
                Text("只影响双击文件时用哪个应用打开，随时可以改回原来的应用。").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Section("复制") {
                Picker("复制为富文本的样式", selection: $settings.copyTheme) {
                    ForEach(CopyTheme.allCases) { Text($0.title).tag($0) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 660)
    }

    private static func name(_ family: String) -> String { NSFontManager.shared.localizedName(forFamily: family, face: nil) }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, step: Double, label: @escaping (Double) -> String) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = ($0 / step).rounded() * step }), in: range)
                    .accessibilityLabel(title)
                Text(label(value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary).frame(width: 58, alignment: .trailing)
            }
        }
    }
}

private struct ThemeCard: View {
    let theme: ReadingTheme
    let selected: Bool
    let action: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = scheme == .dark ? theme.dark : theme.light
        Button(action: action) {
            VStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("标题").font(.system(size: 12, weight: .bold))
                    HStack(spacing: 4) {
                        Text("正文").font(.system(size: 10))
                        Text("链接").font(.system(size: 10)).foregroundStyle(Color(nsColor: NSColor(hex: palette.accent)))
                    }
                }
                .foregroundStyle(Color(nsColor: NSColor(hex: palette.text)))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: NSColor(hex: palette.paper)), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 2 : 1))
                Text(theme.title).font(.system(size: 11))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
