import SwiftUI
import UniformTypeIdentifiers

/// 只看不改全文的文件：PDF、图片、媒体、Office、压缩包等。
/// 这里不读内容，打开几百 MB 的文件也不占内存，解码和局部保存由各引擎的会话完成。
/// 系统让这一组优先匹配，所以只列明确的类型，不能写 public.data 等会盖住文本的上级类型，其余文件由文本文稿兜底
struct UniversalAssetDocument: FileDocument {
    static let readableContentTypes: [UTType] = [
        .pdf, .image, .svg, .rawImage, .livePhoto, .rtf, .rtfd, .epub, .webArchive, .propertyList, .font, .spreadsheet, .presentation, .archive, .audio, .mpeg4Movie, .quickTimeMovie, .avi, .emailMessage, .vCard, .calendarEvent,
    ] + [
        "com.apple.m4v-video", "org.matroska.mkv", "org.webmproject.webm", "com.microsoft.windows-media-wmv", "com.adobe.flash.video",
        "org.openxmlformats.wordprocessingml.document", "org.openxmlformats.wordprocessingml.document.macroenabled", "com.microsoft.word.doc",
        "org.openxmlformats.spreadsheetml.sheet", "org.openxmlformats.spreadsheetml.sheet.macroenabled", "com.microsoft.excel.xls",
        "org.openxmlformats.presentationml.presentation", "com.microsoft.powerpoint.ppt",
        "com.apple.iwork.keynote.key", "com.apple.iwork.keynote.sffkey", "com.apple.iwork.pages.pages", "com.apple.iwork.pages.sffpages", "com.apple.iwork.numbers.numbers", "com.apple.iwork.numbers.sffnumbers",
        "org.7-zip.7-zip-archive", "org.tukaani.xz-archive", "com.rarlab.rar-archive",
        "com.conlin.anypeak.livp", "com.conlin.anypeak.mhtml", "com.conlin.anypeak.sqlite", "com.apple.ical.ics",
    ].compactMap { UTType($0) }
    static let writableContentTypes: [UTType] = []

    init(configuration: ReadConfiguration) throws {}
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { throw CocoaError(.fileWriteNoPermission) }
}
