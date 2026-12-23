import SwiftUI

struct SheetViewer: View {
    let url: URL
    var document: Binding<EditableTextDocument>?
    var body: some View { QuickLookViewer(url: url) }
}
