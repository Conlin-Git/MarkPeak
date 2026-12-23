import SwiftUI

struct WordViewer: View {
    let url: URL

    var body: some View { QuickLookViewer(url: url) }
}
