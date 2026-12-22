import SwiftUI

enum ResumeSheet: String, Identifiable {
    case check, compare
    var id: String { rawValue }
}

struct ResumeReport: Equatable {
    var issues: [ResumeIssue] = []
    /// 从导出的 PDF 里读到的文字
    var text = ""
}

struct ResumeCheckView: View {
    @ObservedObject var session: DocumentSession
    @Environment(\.dismiss) private var dismiss
    @State private var report: ResumeReport?
    @State private var tab = 0
    @State private var round = 0

    var body: some View {
        VStack(spacing: 0) {
            Picker("检查内容", selection: $tab) {
                Text(report.map { "检查结果（\($0.issues.count)）" } ?? "检查结果").tag(0)
                Text("招聘系统读到的文字").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(14)
            Divider()
            Group {
                if let report {
                    if tab == 0 { list(report.issues) } else { extracted(report.text) }
                } else {
                    ProgressView("正在检查…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                let fixes = report?.issues.filter { $0.fix != nil } ?? []
                Button("修正全部 \(fixes.count) 处写法") { apply(fixes) }.disabled(fixes.isEmpty)
                Spacer()
                Button("重新检查") { round += 1 }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 640, height: 480)
        .task(id: round) { report = await session.checkResume() }
    }

    @ViewBuilder private func list(_ issues: [ResumeIssue]) -> some View {
        if issues.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 34)).foregroundStyle(.green)
                Text("没有发现问题，可以投递了")
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: issue.level == .problem ? "exclamationmark.triangle.fill" : "lightbulb")
                                .foregroundStyle(issue.level == .problem ? .orange : .secondary)
                                .accessibilityLabel(issue.level == .problem ? "需要处理" : "建议")
                            Text(issue.message).textSelection(.enabled)
                            Spacer(minLength: 8)
                            if let line = issue.line { Button("定位") { dismiss(); session.reveal(line: line) } }
                            if issue.fix != nil { Button("修正") { apply([issue]) } }
                        }
                        .controlSize(.small)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        Divider()
                    }
                }
            }
        }
    }

    private func extracted(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("招聘系统通常先把 PDF 转成文字再筛选。看看姓名、联系方式和关键词是否完整、顺序是否正常。")
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(14)
            ScrollView {
                Text(text).font(.system(size: 12.5)).lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 14)
            }
        }
    }

    private func apply(_ issues: [ResumeIssue]) {
        session.rewrite({ ResumeCheck.applying(issues, to: $0) }) { round += 1 }
    }
}

struct ResumeCompareView: View {
    @ObservedObject var session: DocumentSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let changes = session.compareWithMain()
        VStack(spacing: 0) {
            HStack {
                Text("与主简历对比").font(.headline)
                Spacer()
                Label("只在主简历", systemImage: "minus").foregroundStyle(.red)
                Label("只在这一版", systemImage: "plus").foregroundStyle(.green)
            }
            .font(.system(size: 12))
            .padding(14)
            Divider()
            if let changes, changes.contains(where: { $0.kind == .added || $0.kind == .removed }) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) { ForEach(changes) { row($0) } }.padding(.vertical, 6)
                }
            } else {
                Text(changes == nil ? "找不到主简历“\(session.resume?.base ?? "")”，它可能已改名或移走" : "正文和主简历完全一样")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("打开主简历") {
                    guard let file = session.fileURL, let base = session.resume?.base else { return }
                    dismiss()
                    DocumentSession.open(ResumeVersions.main(for: file, base: base), beside: session.webView.window)
                }.disabled(changes == nil)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 680, height: 520)
    }

    @ViewBuilder private func row(_ change: ResumeVersions.Change) -> some View {
        let color: Color = change.kind == .added ? .green : change.kind == .removed ? .red : .clear
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(change.kind == .added ? "+" : change.kind == .removed ? "−" : "").font(.system(size: 12.5, design: .monospaced)).foregroundStyle(color).frame(width: 12)
                .accessibilityLabel(change.kind == .added ? "只在这一版" : change.kind == .removed ? "只在主简历" : "")
            Text(change.kind == .skipped ? "… \(change.text)" : change.text)
                .font(.system(size: 12.5))
                .foregroundStyle(change.kind == .skipped ? .tertiary : change.kind == .same ? .secondary : .primary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(color.opacity(0.12))
    }
}
