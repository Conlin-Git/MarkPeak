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
            .hint("简历样式")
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
                    .hint("主题色：\(color.name)")
                    .accessibilityLabel("主题色 \(color.name)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Toggle("智能一页", isOn: Binding(get: { state.onePage }, set: { session.setResume([("one-page", $0 ? "true" : nil)]) }))
                .toggleStyle(.checkbox)
                .hint("自动调整字号、行距和间距，把内容放进一页。正文最小 9 磅")
            Button(state.photo.isEmpty ? "添加形象照…" : "形象照…") {
                if state.photo.isEmpty { session.choosePhoto() } else { showsPhoto = true }
            }
            .popover(isPresented: $showsPhoto, arrowEdge: .bottom) { PhotoOptions(session: session, state: state) { showsPhoto = false } }
            .hint(state.photo.isEmpty ? "选择一张照片放在页头" : "调整形象照的大小、缩放、角度和形状")
            Menu(state.base.isEmpty ? "主简历" : state.job.isEmpty ? "岗位版本" : state.job) {
                ForEach(versions) { version in
                    Toggle(version.title, isOn: Binding(get: { version.url.lastPathComponent == session.fileURL?.lastPathComponent },
                                                       set: { _ in DocumentSession.open(version.url, beside: session.webView.window) }))
                }
                Divider()
                ResumeVersionCommands(session: session)
            }
            .fixedSize()
            .hint("按岗位管理版本")
            Button("投递前检查…") { session.resumeSheet = .check }
                .hint("检查联系方式、没替换的模板内容和页数，不联网")
            Spacer(minLength: 4)
            Text(state.status)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(state.overflow > 0 ? .orange : .secondary)
                .lineLimit(1)
                .hint(state.overflow > 0 ? "已经压到最紧，需要删减一些内容" : "按 A4 纸计算")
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

/// 形象照：相框固定占位，缩放、旋转和取景都在框里进行，正文只避让相框
struct PhotoOptions: View {
    @ObservedObject var session: DocumentSession
    @State private var width: Double
    @State private var crop: PictureCrop.Photo
    @State private var left: Bool
    @State private var editing = false
    let close: () -> Void

    init(session: DocumentSession, state: ResumeState, close: @escaping () -> Void) {
        self.session = session
        self.close = close
        _width = State(initialValue: state.photoWidth)
        _crop = State(initialValue: state.crop)
        _left = State(initialValue: state.photoLeft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                row("大小", $width, 18...40, "\(Int(width.rounded())) 毫米") { ["photoWidth": width.rounded()] }
                row("缩放", $crop.zoom, 1...5, "\(Int((crop.zoom * 100).rounded()))%") { ["photoZoom": crop.zoom] }
                row("旋转", Binding(get: { crop.turn }, set: { crop.turn = $0.rounded() }), -180...180, "\(Int(crop.turn))°") { ["photoTurn": crop.turn] }
                HStack(spacing: 10) {
                    Text("形状")
                    Picker("形状", selection: Binding(get: { crop.shape }, set: { crop.shape = $0; save() })) {
                        ForEach(PictureCrop.Photo.Shape.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden()
                }
                HStack(spacing: 10) {
                    Text("位置")
                    Picker("位置", selection: Binding(get: { left }, set: { left = $0; save() })) {
                        Text("页头左侧").tag(true)
                        Text("页头右侧").tag(false)
                    }.pickerStyle(.segmented).labelsHidden()
                }
            }
            Text("编辑时点选页面上的照片，可以直接拖动取景。原图不会改动。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            HStack {
                Button("换一张…") { close(); session.choosePhoto() }
                Button("还原") { crop = PictureCrop.Photo(shape: crop.shape); save() }
                    .disabled(crop == PictureCrop.Photo(shape: crop.shape))
                Spacer()
                Button("移除") {
                    close()
                    session.setResume([("photo", nil), ("photo-width", nil), ("photo-shape", nil), ("photo-side", nil)] + DocumentSession.photoCropKeys)
                }
            }
        }
        .font(.system(size: 12.5))
        .padding(16)
        .frame(width: 330)
        // 在页面上拖动或撤销后，面板跟着更新
        .onChange(of: session.resume) { _, state in
            guard !editing, let state else { return }
            (width, crop, left) = (state.photoWidth, state.crop, state.photoLeft)
        }
    }

    private func row(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ shown: String, _ live: @escaping () -> [String: Any]) -> some View {
        HStack(spacing: 10) {
            Text(title)
            Slider(value: value, in: range) { active in
                editing = active
                if !active { save() }
            }
            .controlSize(.small)
            .accessibilityLabel("形象照\(title)")
            .onChange(of: value.wrappedValue) { if editing { session.tunePhoto(live()) } }
            Text(shown).monospacedDigit().foregroundStyle(.secondary).frame(width: 50, alignment: .trailing)
        }
    }

    private func save() { session.savePhoto(width: width, crop: crop, left: left) }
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
        Button("选择形象照…") { session.choosePhoto() }.disabled(session.resume == nil)
        Divider()
        Button("投递前检查…") { session.resumeSheet = .check }.disabled(session.resume == nil)
        ResumeVersionCommands(session: session)
    }
}
