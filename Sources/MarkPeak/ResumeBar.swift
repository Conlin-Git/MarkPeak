import AppKit
import SwiftUI

extension ResumeTemplate {
    @MainActor func create() {
        MarkdownDocument.useTemplate(text)
        NSApp.activate()
        NSDocumentController.shared.newDocument(nil)
    }
}

/// 简历文稿顶部的设置栏。所有设置写在文稿的文首信息里，换电脑或用其他工具打开也在
struct ResumeBar: View {
    @ObservedObject var session: DocumentSession
    @ObservedObject private var settings = ReadingSettings.shared // 换主题后重新取色
    @State private var showsPhoto = false
    @State private var versions: [ResumeVersions.Version] = []

    var body: some View {
        let state = session.resume ?? ResumeState()
        HStack(spacing: 12) {
            Picker("简历样式", selection: Binding(get: { state.style }, set: { session.setResume([("resume", $0.rawValue)]) })) {
                ForEach(ResumeState.Style.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("简历样式")
            HStack(spacing: 5) {
                ForEach(ResumeState.colors, id: \.hex) { color in
                    let selected = state.color.caseInsensitiveCompare(color.hex) == .orderedSame
                    Button { session.setResume([("color", color.hex)]) } label: {
                        Circle().fill(Color(nsColor: NSColor(hex: UInt32(color.hex.dropFirst(), radix: 16) ?? 0)))
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.25)))
                            .frame(width: 14, height: 14)
                            .padding(3)
                            .overlay(Circle().strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 2))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("主题色：\(color.name)")
                    .accessibilityLabel("主题色 \(color.name)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Toggle("智能一页", isOn: Binding(get: { state.onePage }, set: { session.setResume([("one-page", $0 ? "true" : nil)]) }))
                .toggleStyle(.checkbox)
                .help("自动调整字号、行距和间距，把内容放进一页。正文最小 9 磅")
            Button(state.photo.isEmpty ? "添加证件照…" : "证件照…") {
                if state.photo.isEmpty { session.choosePhoto() } else { showsPhoto = true }
            }
            .popover(isPresented: $showsPhoto, arrowEdge: .bottom) { PhotoOptions(session: session, width: state.photoWidth) { showsPhoto = false } }
            Menu(state.base.isEmpty ? "主简历" : state.job.isEmpty ? "岗位版本" : state.job) {
                ForEach(versions) { version in
                    Toggle(version.title, isOn: Binding(get: { version.url.lastPathComponent == session.fileURL?.lastPathComponent },
                                                       set: { _ in DocumentSession.open(version.url, beside: session.webView.window) }))
                }
                Divider()
                ResumeVersionCommands(session: session)
            }
            .fixedSize()
            .help("按岗位管理版本")
            Button("投递前检查…") { session.resumeSheet = .check }
            Spacer(minLength: 4)
            Text(state.status)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(state.overflow > 0 ? .orange : .secondary)
                .lineLimit(1)
                .help(state.overflow > 0 ? "已经压到最紧，需要删减一些内容" : "按 A4 纸计算")
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(Color(nsColor: .markpeakPaper))
        .task(id: [session.fileURL?.path ?? "", state.base, state.job]) { await loadVersions() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object as? NSWindow === session.webView.window { Task { await loadVersions() } }
        }
        .sheet(item: $session.resumeSheet) { sheet in
            switch sheet {
            case .check: ResumeCheckView(session: session)
            case .compare: ResumeCompareView(session: session)
            }
        }
    }

    private func loadVersions() async {
        guard let file = session.fileURL, let base = session.resume?.base else { versions = []; return }
        versions = await Task.detached { ResumeVersions.all(for: file, base: base) }.value
    }
}

private struct ResumeVersionCommands: View {
    @ObservedObject var session: DocumentSession
    var body: some View {
        Button("为岗位另存一份…") { session.createVersion() }.disabled(session.resume == nil)
        Button("与主简历对比…") { session.resumeSheet = .compare }.disabled(session.resume?.base.isEmpty != false)
    }
}

private struct PhotoOptions: View {
    let session: DocumentSession
    @State var width: Double
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("宽度")
                Slider(value: $width, in: 18...40) { editing in
                    if !editing { session.setResume([("photo-width", "\(Int(width.rounded()))mm")]) }
                }
                .frame(width: 150)
                .accessibilityLabel("证件照宽度")
                Text("\(Int(width.rounded())) 毫米").monospacedDigit().frame(width: 56, alignment: .trailing)
            }
            HStack {
                Button("换一张…") { close(); session.choosePhoto() }
                Button("移除") { close(); session.setResume([("photo", nil), ("photo-width", nil)]) }
            }
        }
        .padding(16)
    }
}

/// 「简历」菜单
struct ResumeCommands: View {
    let session: DocumentSession?

    var body: some View {
        ForEach(ResumeTemplate.allCases) { template in
            Button("新建\(template.title)") { template.create() }
        }
        Divider()
        if let session { ResumeDocumentCommands(session: session) }
    }
}

private struct ResumeDocumentCommands: View {
    @ObservedObject var session: DocumentSession

    var body: some View {
        Toggle("用简历样式排版", isOn: Binding(get: { session.resume != nil }, set: { _ in session.toggleResume() }))
        Toggle("智能一页", isOn: Binding(get: { session.resume?.onePage == true }, set: { session.setResume([("one-page", $0 ? "true" : nil)]) }))
            .disabled(session.resume == nil)
        Button("选择证件照…") { session.choosePhoto() }.disabled(session.resume == nil)
        Divider()
        Button("投递前检查…") { session.resumeSheet = .check }.disabled(session.resume == nil)
        ResumeVersionCommands(session: session)
    }
}
