import SwiftUI

struct PDFViewer: View {
    let url: URL

    var body: some View { QuickLookViewer(url: url) }
}
