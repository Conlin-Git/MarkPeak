import SwiftUI

struct ImageOptions: Equatable {
    enum Width: String, CaseIterable, Identifiable {
        case phone, desktop
        var id: String { rawValue }
        var title: String { self == .phone ? "手机" : "桌面" }
        var points: CGFloat { self == .phone ? 430 : 860 }
        var scale: CGFloat { self == .phone ? 3 : 2 }
    }

    var width = Width.phone
    var dark = false

    init() {}

    init(defaults: UserDefaults) {
        width = Width(rawValue: defaults.string(forKey: "imageWidth") ?? "") ?? .phone
        dark = defaults.bool(forKey: "imageDark")
    }

    func save(to defaults: UserDefaults) {
        defaults.set(width.rawValue, forKey: "imageWidth")
        defaults.set(dark, forKey: "imageDark")
    }
}

/// 保存面板里的导出选项，记住上次的选择
@MainActor
final class ExportChoices: ObservableObject {
    @Published var pdf = PDFOptions(defaults: .standard)
    @Published var image = ImageOptions(defaults: .standard)
}

struct PDFOptionsView: View {
    @ObservedObject var choices: ExportChoices
    var body: some View {
        HStack(spacing: 18) {
            Picker("纸张", selection: $choices.pdf.paper) {
                ForEach(PDFOptions.Paper.allCases) { Text($0.title).tag($0) }
            }.fixedSize()
            Toggle("页码", isOn: $choices.pdf.pageNumbers)
            Toggle("目录书签", isOn: $choices.pdf.bookmarks)
        }.padding(14)
    }
}

struct ImageOptionsView: View {
    @ObservedObject var choices: ExportChoices
    var body: some View {
        HStack(spacing: 18) {
            Picker("宽度", selection: $choices.image.width) {
                ForEach(ImageOptions.Width.allCases) { Text($0.title).tag($0) }
            }.fixedSize()
            Picker("外观", selection: $choices.image.dark) {
                Text("浅色").tag(false)
                Text("深色").tag(true)
            }.fixedSize()
        }.padding(14)
    }
}
