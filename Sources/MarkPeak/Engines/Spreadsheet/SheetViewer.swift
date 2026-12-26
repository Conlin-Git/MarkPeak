import SwiftUI

/// 表格。CSV / TSV 带着文本文稿时可以编辑，其余看文件内容决定
struct SheetViewer: View {
    let url: URL
    var document: Binding<EditableTextDocument>?
    /// 更大的文本表格读进网页会占用几个 GB 内存，改为按行浏览
    static let textLimit = EditableTextDocument.tableLimit

    init(url: URL, document: Binding<EditableTextDocument>? = nil) {
        self.url = url
        self.document = document
    }

    var body: some View {
        if ["csv", "tsv"].contains(url.pathExtension.lowercased()), (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > Self.textLimit {
            LargeTextView(url: url)
        } else {
            SheetContent(url: url, document: document)
        }
    }
}

private struct SheetContent: View {
    let url: URL
    let document: Binding<EditableTextDocument>?
    @StateObject private var session: SheetSession
    @ObservedObject private var settings = ReadingSettings.shared
    @Environment(\.colorScheme) private var scheme

    init(url: URL, document: Binding<EditableTextDocument>?) {
        self.url = url
        self.document = document
        _session = StateObject(wrappedValue: SheetSession(url: url))
    }

    var body: some View {
        AssetShell(url: url, session: session) {
            switch session.phase {
            case .locked: ExternalOnly(url: url, reason: "文件有密码保护，请用 Excel 或 Numbers 打开。")
            case .unreadable: QuickLookCanvas(url: url)
            case .loading, .ready: table
            }
        }
        .onAppear {
            session.applyTheme(dark: scheme == .dark)
            if let document { session.write = { document.wrappedValue.text = $0 } }
            session.start(document?.wrappedValue.text)
        }
        .onDisappear { session.close() }
        .onChange(of: document?.wrappedValue.sourceVersion) { if let document { session.sync(document.wrappedValue.text) } }
        .onChange(of: scheme) { session.applyTheme(dark: $1 == .dark) }
        .onChange(of: settings.style) { session.applyTheme(dark: scheme == .dark) }
    }

    private var table: some View {
        VStack(spacing: 0) {
            ViewerBar {
                ViewerTool("rectangle.topthird.inset.filled", session.frozen ? "取消冻结标题行" : "冻结标题行", active: session.frozen) { session.toggleFreeze() }
                ViewerTool("line.3.horizontal.decrease", session.filtering ? "关闭筛选" : "按列筛选", active: session.filtering) { session.toggleFilter() }
                ViewerTool("magnifyingglass", "查找（⌘F）") { session.showFind() }
                ViewerSeparator()
                ViewerTool("doc.on.doc", "把选中区域复制为 Markdown 表格") { Task { await session.copyMarkdown() } }
                if session.isText, !session.readonly {
                    OfficeMenu(symbol: "tablecells", help: "插入或删除行列") {
                        ForEach(SheetSession.structures.indices, id: \.self) { index in
                            if index == 3 { Divider() }
                            Button(SheetSession.structures[index].0) { session.restructure(SheetSession.structures[index].1) }
                        }
                    }
                }
                OfficeMenu(symbol: "square.and.arrow.up", help: "导出当前表格") {
                    Button("导出 CSV…") { session.exportCSV() }
                    Button("导出 PDF…") { session.exportPDF() }
                }
            }
            .disabled(session.phase != .ready)
            if session.conflict {
                OfficeNotice(symbol: "exclamationmark.triangle", text: "文件已被其他应用修改。") {
                    Button("载入新内容") { session.useDisk() }
                    Button("保存我的修改") { session.keepMine() }
                }
            } else if !session.reason.isEmpty {
                OfficeNotice(symbol: "lock", text: session.reason) {
                    ForEach(Self.editors(for: url), id: \.self) { app in
                        Button("用 \(FileManager.default.displayName(atPath: app.path)) 打开") { NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) }
                    }
                }
            }
            CanvasView(canvas: session.canvas)
                .overlay { if session.phase == .loading { ProgressView().controlSize(.small) } }
                .overlay(alignment: .topTrailing) { OfficeFindBar(find: session.find) }
            Divider()
            footer
        }
        .background(Color(nsColor: .markpeakPaper))
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if session.sheets.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(session.sheets.indices, id: \.self) { index in
                            SheetTab(title: session.sheets[index], active: index == session.current) { session.show(index) }
                        }
                    }
                }
                .frame(maxWidth: tabsWidth)
            }
            Text(session.selection.range).foregroundStyle(.primary).fixedSize()
            Text(session.selection.content).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
            Text(size).fixedSize()
            if let table = session.table, let document { Text("\(table.separatorName) · \(document.wrappedValue.format.title)").fixedSize() }
        }
        .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
        .padding(.horizontal, 12).frame(height: 28)
    }

    /// 标签不多时只占自己的宽度，多了可以横向滚动
    private var tabsWidth: CGFloat {
        session.sheets.reduce(0) { $0 + ($1 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold)]).width + 24 }
    }

    private var size: String {
        let selection = session.selection
        guard selection.rows > 0 else { return "" }
        return selection.shown >= 0 ? "筛选出 \(selection.shown.formatted()) 行" : "\(selection.rows.formatted()) 行 × \(selection.columns.formatted()) 列"
    }

    /// 能完整编辑表格的应用
    static func editors(for url: URL) -> [URL] {
        let known: Set<String> = ["com.microsoft.Excel", "com.apple.iWork.Numbers", "com.kingsoft.wpsoffice.mac"]
        return Array(Workspace.otherApps(for: url).filter { known.contains(Bundle(url: $0)?.bundleIdentifier ?? "") }.prefix(2))
    }
}

private struct SheetTab: View {
    let title: String
    let active: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11.5, weight: active ? .semibold : .regular)).lineLimit(1)
                .padding(.horizontal, 10).frame(height: 20)
                .foregroundStyle(active ? Color.accentColor : .primary.opacity(0.75))
                .background(active ? Color.accentColor.opacity(0.14) : .primary.opacity(hovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cursor(.pointingHand, hovering: $hovering)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct CanvasView: NSViewRepresentable {
    let canvas: OfficeCanvas
    func makeNSView(context: Context) -> OfficeCanvas { canvas }
    func updateNSView(_ view: OfficeCanvas, context: Context) {}
}
