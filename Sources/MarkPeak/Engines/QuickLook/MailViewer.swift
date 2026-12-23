import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct MailViewer: View {
    let mail: MailMessage
    let source: URL
    let shell: ShellState
    @State private var showsText = false
    @State private var preview: AttachmentPreview?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(mail.subject.isEmpty ? "无主题" : mail.subject).font(.system(size: 18, weight: .semibold)).textSelection(.enabled)
                    Spacer()
                    if mail.html != nil, mail.text != nil {
                        Picker("正文格式", selection: $showsText) { Text("网页").tag(false); Text("纯文本").tag(true) }
                            .pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small).hint("正文按网页或纯文本显示")
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    CardRow("发件人", mail.from)
                    CardRow("收件人", mail.to)
                    CardRow("抄送", mail.cc)
                    CardRow("时间", mail.date)
                }
                .font(.system(size: 12.5)).lineLimit(4)
                if mail.hasRemoteImages, !showsText { Text("正文里的网络图片没有加载，避免发件人知道你打开了邮件").font(.system(size: 11.5)).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            Group {
                if let html = mail.html, !showsText { MailBody(html: html, images: mail.images) } else { MailText(text: mail.text ?? "（没有正文）") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !mail.attachments.isEmpty {
                Divider()
                ViewThatFits(in: .vertical) {
                    attachments
                    ScrollView { attachments }
                }
                .frame(maxHeight: 132)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(Color(nsColor: .markpeakPaper))
        .sheet(item: $preview) { preview in
            VStack(spacing: 0) {
                HStack {
                    Text(preview.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer()
                    Button("关闭") {
                        preview.remove() // onDisappear 要等面板真正销毁，可能很晚
                        self.preview = nil
                    }
                    .keyboardShortcut(.cancelAction)
                }
                .padding(12)
                Divider()
                ViewerContent(url: preview.url).environment(\.isEmbeddedViewer, true).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: 820, height: 600)
            .onDisappear { preview.remove() }
        }
    }

    private var attachments: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 8)], alignment: .leading, spacing: 8) {
            ForEach(mail.attachments) { row($0) }
        }
        .padding(12)
    }

    private func row(_ attachment: MailMessage.Attachment) -> some View {
        HStack(spacing: 8) {
            Button { open(attachment) } label: {
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (attachment.name as NSString).pathExtension) ?? .data)).resizable().frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(attachment.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        Text(Int64(attachment.size).formatted(.byteCount(style: .file))).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointingHandCursor().hint("预览附件")
            ViewerTool("square.and.arrow.down", "存储附件…") { save(attachment) }
        }
        .padding(.leading, 8).padding(.trailing, 4).frame(height: 44)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private func open(_ attachment: MailMessage.Attachment) {
        Task {
            do { preview = try await Task.detached { try AttachmentPreview(attachment, from: source) }.value } catch { shell.present(error) }
        }
    }

    private func save(_ attachment: MailMessage.Attachment) {
        Task {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = AttachmentPreview.safeName(attachment.name)
            guard let window = shell.window ?? NSApp.keyWindow, await panel.beginSheetModal(for: window) == .OK, let target = panel.url else { return }
            do {
                try await Task.detached { try AttachmentPreview.write(attachment, to: target, from: source) }.value
                shell.flash("已保存「\(target.lastPathComponent)」")
            } catch { shell.present(error) }
        }
    }
}

/// 预览附件时临时存出的文件，关闭后删除
struct AttachmentPreview: Identifiable, Sendable {
    let id = UUID()
    let url: URL

    init(_ attachment: MailMessage.Attachment, from source: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AnyPeak-附件-\(id.uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(Self.safeName(attachment.name))
        try Self.write(attachment, to: url, from: source)
    }

    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

    /// 附件名由发件人决定，去掉路径和隐藏文件的点号
    static func safeName(_ name: String) -> String {
        let last = name.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters).union(.newlines)).last { !$0.isEmpty } ?? ""
        var clean = String(last.trimmingCharacters(in: .whitespaces).drop { $0 == "." })
        while clean.utf8.count > 200 { clean.remove(at: clean.index(clean.startIndex, offsetBy: clean.count / 2)) }
        return clean.isEmpty ? "附件" : clean
    }

    /// 邮件带着下载隔离标记时，附件也带上，打开程序类附件时系统仍会检查
    static func write(_ attachment: MailMessage.Attachment, to target: URL, from source: URL) throws {
        try attachment.part.decoded.write(to: target, options: .atomic)
        guard let mark = try source.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties else { return }
        var values = URLResourceValues(), target = target
        values.quarantineProperties = mark
        try target.setResourceValues(values)
    }
}

/// HTML 正文：不运行脚本、不联网，内嵌图片从邮件里取
private struct MailBody: NSViewRepresentable {
    let html: String
    let images: [Int: MIMEPart]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let holder = NSView()
        let (html, images, coordinator) = (Data(Self.styled(html).utf8), images, context.coordinator)
        let token = coordinator.handler.register(.provider { path in
            if path == "index.html" { return (html, "text/html; charset=utf-8") }
            guard path.hasPrefix("cid/"), let part = Int(path.dropFirst(4)).flatMap({ images[$0] }) else { return nil }
            return (part.decoded, part.type)
        }, policy: FileSchemeHandler.documentPolicy)
        Task {
            let web = await OfflineWebView.make(handler: coordinator.handler, scripts: false)
            web.navigationDelegate = coordinator
            web.frame = holder.bounds
            web.autoresizingMask = [.width, .height]
            holder.addSubview(web)
            web.load(URLRequest(url: FileSchemeHandler.url(token, "index.html")))
        }
        return holder
    }

    func updateNSView(_ view: NSView, context: Context) {}

    /// 没写字体的邮件不用网页默认的宋体。样式放进 head，不影响邮件自己的声明
    static func styled(_ html: String) -> String {
        let style = "<style>:root{color-scheme:light}body{font:14px -apple-system,sans-serif;margin:16px 20px;overflow-wrap:break-word}img{max-width:100%}</style>"
        guard let head = html.range(of: #"<head(\s[^>]*)?>"#, options: [.regularExpression, .caseInsensitive]) else { return html.range(of: "<html", options: .caseInsensitive) == nil ? style + html : html }
        return html.replacingCharacters(in: head, with: html[head] + style)
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let handler = FileSchemeHandler()

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType == .linkActivated {
                if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                // 正文里的目录跳转
                return url.scheme == FileSchemeHandler.scheme && url.fragment != nil ? .allow : .cancel
            }
            return url.scheme == FileSchemeHandler.scheme ? .allow : .cancel
        }
    }
}

private struct MailText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 15, height: 14)
        view.font = .systemFont(ofSize: 14)
        view.textColor = .labelColor
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
