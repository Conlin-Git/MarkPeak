import SwiftUI

/// 表格和 Word 共用的查找条。实际查找在网页里进行，这里只管输入和结果计数
@MainActor
final class OfficeFind: ObservableObject {
    @Published var visible = false
    @Published var query = ""
    @Published private(set) var status = ""
    @Published private(set) var count = 0
    @Published private(set) var focus = 0
    var search: ((String) async -> [String: Any]?)?
    var step: ((Int) async -> [String: Any]?)?
    var clear: (() -> Void)?

    func show() { visible = true; focus += 1; if !query.isEmpty { run() } }
    func hide() { visible = false; clear?() }
    func run() { let query = query; Task { let found = await search?(query); if query == self.query { update(found) } } }
    func next(_ by: Int) {
        guard visible else { show(); return }
        Task { update(await step?(by)) }
    }

    func changed(_ result: [String: Any]) {
        guard visible, result["query"] as? String == query else { return }
        update(result)
    }

    private func update(_ result: [String: Any]?) {
        count = (result?["count"] as? NSNumber)?.intValue ?? 0
        let index = (result?["index"] as? NSNumber)?.intValue ?? 0
        let total = result?["limited"] as? Bool == true ? "5,000+" : "\(count)"
        status = query.isEmpty ? "" : count == 0 ? "无结果" : index == 0 ? "共 \(total) 处" : "\(index)/\(total)"
    }
}

struct OfficeFindBar: View {
    @ObservedObject var find: OfficeFind
    @FocusState private var focused: Bool

    var body: some View {
        if find.visible {
            HStack(spacing: 4) {
                TextField("查找", text: $find.query).textFieldStyle(.roundedBorder).frame(width: 200).focused($focused)
                    .onSubmit { find.next(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? -1 : 1) }
                Text(find.status).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 52)
                ViewerTool("chevron.up", "上一个（⇧⌘G）", disabled: find.count == 0) { find.next(-1) }
                ViewerTool("chevron.down", "下一个（⌘G）", disabled: find.count == 0) { find.next(1) }
                ViewerTool("xmark", "关闭查找（Esc）") { find.hide() }
            }
            .controlSize(.small)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
            .padding(10)
            .onExitCommand { find.hide() }
            .onAppear { focused = true }
            .onChange(of: find.focus) { focused = true }
            .onChange(of: find.query) { find.run() }
        }
    }
}

/// 工具条下方的一行说明，右侧可以带按钮
struct OfficeNotice<Actions: View>: View {
    let symbol: String
    let text: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(text).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            HStack(spacing: 6) { actions }.controlSize(.small).fixedSize()
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.08))
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// 工具条里的下拉菜单，与图标按钮同样大小
struct OfficeMenu<Content: View>: View {
    let symbol: String
    let help: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu { content } label: { Image(systemName: symbol) }
            .menuStyle(.button).buttonStyle(ToolButtonStyle()).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(help).hint(help)
    }
}
