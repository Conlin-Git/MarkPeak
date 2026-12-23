import SwiftUI

struct ImageViewer: View {
    let url: URL

    var body: some View { QuickLookViewer(url: url) }
}
