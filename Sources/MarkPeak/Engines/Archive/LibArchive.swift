import Foundation

/// 系统自带的 libarchive。SDK 里没有它的头文件，按公开接口声明用到的函数，运行时取地址
enum LibArchive {
    typealias Handle = OpaquePointer
    typealias Entry = OpaquePointer

    private static let library = dlopen("/usr/lib/libarchive.2.dylib", RTLD_LAZY)
    private static func symbol<T>(_ name: String) -> T { unsafeBitCast(dlsym(library, name)!, to: T.self) }

    typealias Call = @convention(c) (Handle) -> Int32
    static let new: @convention(c) () -> Handle? = symbol("archive_read_new")
    static let free: Call = symbol("archive_read_free")
    static let open: @convention(c) (Handle, UnsafePointer<CChar>, Int) -> Int32 = symbol("archive_read_open_filename")
    static let passphrase: @convention(c) (Handle, UnsafePointer<CChar>) -> Int32 = symbol("archive_read_add_passphrase")
    static let next: @convention(c) (Handle, UnsafeMutablePointer<Entry?>) -> Int32 = symbol("archive_read_next_header")
    static let block: @convention(c) (Handle, UnsafeMutablePointer<UnsafeRawPointer?>, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Int64>) -> Int32 = symbol("archive_read_data_block")
    static let message: @convention(c) (Handle) -> UnsafePointer<CChar>? = symbol("archive_error_string")
    static let formatName: @convention(c) (Handle) -> UnsafePointer<CChar>? = symbol("archive_format_name")
    static let format: Call = symbol("archive_format")
    static let filter: @convention(c) (Handle, Int32) -> Int32 = symbol("archive_filter_code")

    static let path: @convention(c) (Entry) -> UnsafePointer<CChar>? = symbol("archive_entry_pathname")
    static let pathUTF8: @convention(c) (Entry) -> UnsafePointer<CChar>? = symbol("archive_entry_pathname_utf8")
    static let symlink: @convention(c) (Entry) -> UnsafePointer<CChar>? = symbol("archive_entry_symlink")
    static let hardlink: @convention(c) (Entry) -> UnsafePointer<CChar>? = symbol("archive_entry_hardlink")
    static let type: @convention(c) (Entry) -> mode_t = symbol("archive_entry_filetype")
    static let permissions: @convention(c) (Entry) -> mode_t = symbol("archive_entry_perm")
    static let hasSize: @convention(c) (Entry) -> Int32 = symbol("archive_entry_size_is_set")
    static let size: @convention(c) (Entry) -> Int64 = symbol("archive_entry_size")
    static let sparseCount: @convention(c) (Entry) -> Int32 = symbol("archive_entry_sparse_count")
    static let hasDate: @convention(c) (Entry) -> Int32 = symbol("archive_entry_mtime_is_set")
    static let date: @convention(c) (Entry) -> time_t = symbol("archive_entry_mtime")
    static let encrypted: @convention(c) (Entry) -> Int32 = symbol("archive_entry_is_encrypted")

    static let ok: Int32 = 0, end: Int32 = 1, warning: Int32 = -20, failed: Int32 = -25
    static let rawFormat: Int32 = 0x90000

    /// 不用 support_*_all：里面有几种要靠外部命令解压，还有会把普通文本认成清单的格式
    private static let supports = ["format_raw", "filter_gzip", "filter_bzip2", "filter_compress", "filter_xz", "filter_lzma", "filter_lzip",
                                   "format_zip", "format_7zip", "format_tar", "format_gnutar", "format_rar", "format_rar5", "format_cab", "format_cpio", "format_iso9660", "format_lha", "format_xar", "format_ar"]
        .compactMap { dlsym(library, "archive_read_support_" + $0).map { unsafeBitCast($0, to: Call.self) } }
    /// single：只解压缩层，内容原样给出
    static func enable(_ archive: Handle, single: Bool) { supports.prefix(single ? 7 : supports.count).forEach { _ = $0(archive) } }

    /// 文件名按当前线程的语言环境转换。应用默认是 C 环境，中文名会取不到
    private static let utf8 = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil) ?? newlocale(LC_CTYPE_MASK, "UTF-8", nil)
    static func withUTF8<T>(_ work: () throws -> T) rethrows -> T {
        let previous = uselocale(utf8)
        defer { uselocale(previous) }
        return try work()
    }
}
