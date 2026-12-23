import SwiftUI

struct ArchiveViewer: View {
    let url: URL

    var body: some View { QuickLookViewer(url: url) }
}
