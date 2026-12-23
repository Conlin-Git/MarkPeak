import UniformTypeIdentifiers

extension EditableTextDocument {
    /// 能当文本编辑的类型。第一项是新建文稿的默认格式，末尾两项兜底接收系统不认识的文件
    static let textTypes: [UTType] = [.markdownText, .plainText, .json, .xml, .yaml, .html, .commaSeparatedText, .tabSeparatedText, .sourceCode, .script, .log, .text, .mpeg2TransportStream, .data, .package]
}
