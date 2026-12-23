import AudioToolbox
import AVFoundation

/// 音视频文件的参数和标签
struct MediaInfo: Equatable, Sendable {
    var duration = 0.0
    /// 按拍摄方向转正后的尺寸，纯音频为 nil
    var size: CGSize?
    var frameRate = 0.0
    var videoCodec: String?
    var audioCodec: String?
    var bitRate = 0.0
    var channels = 0
    var sampleRate = 0.0
    var title: String?
    var artist: String?
    var album: String?
    var artwork: Data?

    var isVideo: Bool { size != nil }

    var summary: [String] {
        var items: [String] = []
        if let size { items.append("\(Int(size.width)) × \(Int(size.height))") }
        if isVideo, frameRate > 0 { items.append("\(Self.number(frameRate, 2)) 帧/秒") }
        if let videoCodec { items.append(videoCodec) }
        if bitRate > 0 { items.append(bitRate >= 1_000_000 ? "\(Self.number(bitRate / 1_000_000, 1)) Mbps" : "\(Int((bitRate / 1000).rounded())) kbps") }
        if duration > 0 { items.append(Self.clock(duration)) }
        if let audioCodec {
            let layout = [1: "单声道", 2: "立体声", 6: "5.1 声道", 8: "7.1 声道"][channels] ?? "\(channels) 声道"
            items.append("\(audioCodec) \(layout) \(Self.number(sampleRate / 1000, 1)) kHz")
        }
        return items
    }

    static func number(_ value: Double, _ digits: Int) -> String {
        value.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never))
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: 读取

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    static func load(_ url: URL) async throws -> (asset: AVURLAsset, info: MediaInfo) {
        let options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        var asset = AVURLAsset(url: url, options: options)
        // 系统按扩展名认格式，扩展名缺失或写错时改用文件头判断
        if try await !asset.load(.isPlayable), let mime = mime(FileKindRouter.head(of: url)) {
            asset = AVURLAsset(url: url, options: options.merging([AVURLAssetOverrideMIMETypeKey: mime]) { $1 })
        }
        let (playable, protected) = try await asset.load(.isPlayable, .hasProtectedContent)
        guard playable else {
            throw Problem(protected ? "这个文件受版权保护，只能用购买它的应用播放。" : "系统播放器解不开这个文件，可能是格式不支持或文件不完整。")
        }

        var info = MediaInfo()
        info.duration = try await asset.load(.duration).seconds
        if !info.duration.isFinite { info.duration = 0 }
        var dataRate = 0.0
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let (formats, rate) = try await track.load(.formatDescriptions, .estimatedDataRate)
            dataRate += Double(rate)
            guard info.audioCodec == nil, let format = formats.first, let basic = format.audioStreamBasicDescription else { continue }
            info.audioCodec = codec(format.mediaSubType.rawValue)
            info.channels = Int(basic.mChannelsPerFrame)
            info.sampleRate = basic.mSampleRate
        }
        let videos = try await asset.loadTracks(withMediaType: .video)
        for track in videos {
            let (natural, transform, frameRate, formats, decodable) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions, .isDecodable)
            let name = formats.first.map { codec($0.mediaSubType.rawValue) }
            guard decodable else {
                if videos.count == 1 { throw Problem("系统解不了 \(name ?? "这种") 编码的视频。") }
                continue
            }
            let turned = CGRect(origin: .zero, size: natural).applying(transform)
            info.size = CGSize(width: turned.width.rounded(), height: turned.height.rounded())
            info.frameRate = Double(frameRate)
            info.videoCodec = name
            break
        }
        await info.readTags(asset, url)
        // 音频按音轨算，封面不计入；视频和读不到的按整个文件算
        if !info.isVideo, dataRate > 0 { info.bitRate = dataRate }
        if info.bitRate == 0, info.duration > 0 {
            info.bitRate = Double((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) * 8 / info.duration
        }
        return (asset, info)
    }

    private mutating func readTags(_ asset: AVURLAsset, _ url: URL) async {
        for item in (try? await asset.load(.commonMetadata)) ?? [] {
            let text = try? await item.load(.stringValue)
            switch item.commonKey {
            case .commonKeyTitle: title = title ?? text
            case .commonKeyArtist: artist = artist ?? text
            case .commonKeyAlbumName: album = album ?? text
            case .commonKeyArtwork: if artwork == nil { artwork = try? await item.load(.dataValue) }
            default: break
            }
        }
        // AVFoundation 读不出 FLAC 的标签、封面和多数音频的码率，AudioToolbox 可以
        guard !isVideo else { return }
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return }
        defer { AudioFileClose(file) }
        func object<T: AnyObject>(_ property: AudioFilePropertyID) -> T? {
            var value: Unmanaged<T>?, size = UInt32(MemoryLayout<Unmanaged<T>?>.size)
            return AudioFileGetProperty(file, property, &size, &value) == noErr ? value?.takeRetainedValue() : nil
        }
        if let tags = (object(kAudioFilePropertyInfoDictionary) as CFDictionary?) as? [String: Any] {
            title = title ?? tags[kAFInfoDictionary_Title] as? String
            artist = artist ?? tags[kAFInfoDictionary_Artist] as? String
            album = album ?? tags[kAFInfoDictionary_Album] as? String
        }
        if artwork == nil { artwork = (object(kAudioFilePropertyAlbumArtwork) as CFData?) as Data? }
        var rate: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        if AudioFileGetProperty(file, kAudioFilePropertyBitRate, &size, &rate) == noErr { bitRate = Double(rate) }
    }

    static func mime(_ head: [UInt8]) -> String? {
        func text(_ value: String, at offset: Int = 0) -> Bool { head.dropFirst(offset).starts(with: value.utf8) }
        if text("ftyp", at: 4) { return text("qt", at: 8) ? "video/quicktime" : text("M4A", at: 8) ? "audio/mp4" : "video/mp4" }
        if text("fLaC") { return "audio/flac" }
        if text("RIFF"), text("WAVE", at: 8) { return "audio/wav" }
        if text("FORM"), text("AIF", at: 8) { return "audio/aiff" }
        if text("ID3") { return "audio/mpeg" }
        guard head.count > 1, head[0] == 0xFF, head[1] & 0xE0 == 0xE0 else { return nil }
        return head[1] & 0x06 == 0 ? "audio/aac" : "audio/mpeg"
    }

    static func codec(_ type: FourCharCode) -> String {
        let code = String(bytes: [24, 16, 8, 0].map { UInt8(type >> $0 & 0xFF) }, encoding: .isoLatin1)!.trimmingCharacters(in: .whitespaces.union(.controlCharacters))
        switch code {
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "dvh1", "dvhe": return "杜比视界"
        case "av01": return "AV1"
        case "vp08": return "VP8"
        case "vp09": return "VP9"
        case "mp4v": return "MPEG-4"
        case "jpeg", "mjpa", "mjpb", "dmb1": return "Motion JPEG"
        case "aac", "aach", "aacp": return "AAC"
        case ".mp3": return "MP3"
        case "flac": return "FLAC"
        case "alac": return "ALAC"
        case "lpcm": return "PCM"
        case "ac-3": return "杜比数字"
        case "ec-3": return "杜比数字+"
        case "opus": return "Opus"
        case _ where code.hasPrefix("ap"): return "ProRes"
        default: return code
        }
    }
}
