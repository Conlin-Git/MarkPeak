import SwiftUI

struct MediaViewer: View {
    let url: URL

    var body: some View { QuickLookViewer(url: url) }
}
