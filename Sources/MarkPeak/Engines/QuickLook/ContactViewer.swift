import SwiftUI

struct ContactViewer: View {
    let file: ContactFile

    var body: some View {
        VStack(spacing: 0) {
            ViewerBar { Text("\(file.cards.count) 张名片").font(.system(size: 12)).foregroundStyle(.secondary) }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 340), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                    ForEach(file.cards) { ContactCard(card: $0) }
                }
                .frame(maxWidth: file.cards.count > 1 ? 1100 : 560).frame(maxWidth: .infinity).padding(20)
            }
        }
        .background(Color(nsColor: .markpeakPaper))
    }
}

private struct ContactCard: View {
    let card: ContactFile.Card
    @State private var photo: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Group {
                    if let photo {
                        Image(nsImage: photo).resizable().scaledToFill()
                    } else {
                        Circle().fill(Color.accentColor.opacity(0.16)).overlay(Text(String(card.name.prefix(1)).uppercased()).font(.system(size: 26, weight: .medium)).foregroundStyle(Color.accentColor))
                    }
                }
                .frame(width: 64, height: 64).clipShape(Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.name.isEmpty ? "未命名" : card.name).font(.system(size: 17, weight: .semibold))
                    ForEach([card.company, card.jobTitle].filter { !$0.isEmpty }, id: \.self) { Text($0).foregroundStyle(.secondary) }
                }
                .textSelection(.enabled)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 8) {
                let items = card.phones + card.emails + card.addresses
                ForEach(items.indices, id: \.self) { CardRow(items[$0].label, items[$0].value) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .task {
            guard let data = card.photo else { return }
            photo = await Task.detached { Self.thumbnail(MIMEText.base64(data)) }.value
        }
    }

    /// 头像可能是几千像素的原图，缩小后再显示
    private nonisolated static func thumbnail(_ data: Data) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 192] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }
}
