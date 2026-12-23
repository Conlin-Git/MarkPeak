import SwiftUI

struct CalendarViewer: View {
    let file: CalendarFile

    var body: some View {
        VStack(spacing: 0) {
            ViewerBar { Text([file.name, "\(file.events.count) 个事件"].compactMap { $0 }.joined(separator: "  ·  ")).font(.system(size: 12)).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) { ForEach(file.events) { EventCard(event: $0) } }
                    .frame(maxWidth: 680).frame(maxWidth: .infinity).padding(20)
            }
        }
        .background(Color(nsColor: .markpeakPaper))
    }
}

private struct EventCard: View {
    let event: CalendarFile.Event

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(event.title.isEmpty ? "无标题" : event.title).font(.system(size: 17, weight: .semibold)).textSelection(.enabled)
                if let badge = event.badge {
                    Text(badge).font(.system(size: 11)).foregroundStyle(.orange).padding(.horizontal, 7).padding(.vertical, 2).background(Color.orange.opacity(0.14), in: Capsule())
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                CardRow("时间", event.time)
                CardRow("本机时间", event.localTime ?? "")
                CardRow("重复", event.repeats ?? "")
                CardRow("地点", event.location)
                CardRow("组织者", event.organizer)
                CardRow("参与人", event.people.map { $0.name + ($0.status.map { "（\($0)）" } ?? "") }.joined(separator: "\n"))
                CardRow("备注", event.note)
            }
        }
        .card()
    }
}
