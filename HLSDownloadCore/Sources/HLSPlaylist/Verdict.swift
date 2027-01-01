import Foundation

/// Whether a stream can be downloaded. Anything but `vod` is refused with `message`.
public enum StreamVerdict: Error, Equatable, Sendable {
    /// A complete stream that can be downloaded.
    case vod
    /// Still growing: it has no end yet.
    case live
    /// Needs a key system (DRM) or an encryption this app cannot undo.
    case protected(String)
    case unsupported(String)

    public var message: String? {
        switch self {
        case .vod: return nil
        case .live: return "Live streams are not supported yet."
        case .protected(let reason): return "This stream is protected (\(reason)) and cannot be downloaded."
        case .unsupported(let reason): return "This stream cannot be downloaded: \(reason)."
        }
    }

    public static func of(_ playlist: MediaPlaylist) -> StreamVerdict {
        if playlist.iFramesOnly { return .unsupported("it only holds preview pictures") }
        for segment in playlist.segments {
            for keys in [segment.keys, segment.initSection?.keys ?? []] where !keys.isEmpty {
                if !keys.contains(where: canUse) { return .protected(describe(keys)) }
            }
        }
        if !playlist.hasEndList, playlist.kind != .vod { return .live }
        if playlist.segments.isEmpty { return .unsupported("it lists no segments") }
        if playlist.segments.contains(where: \.isGap) { return .unsupported("parts of it are missing on the server") }
        return .vod
    }

    /// A master playlist may announce its keys ahead. It is refused early only when none of them could ever be used.
    public static func of(_ master: MasterPlaylist) -> StreamVerdict {
        if !master.sessionKeys.isEmpty, !master.sessionKeys.contains(where: canUse) { return .protected(describe(master.sessionKeys)) }
        if master.variants.isEmpty { return .unsupported("it lists no qualities") }
        return .vod
    }

    /// Only plain AES-128 with a key file on a web server, which players fetch the same way.
    static func canUse(_ key: EncryptionKey) -> Bool {
        guard key.method == .aes128, key.keyFormat == "identity", let scheme = key.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func describe(_ keys: [EncryptionKey]) -> String {
        let formats = keys.map { $0.keyFormat.lowercased() }
        if formats.contains(where: { $0.contains("apple.streamingkeydelivery") }) { return "FairPlay DRM" }
        if formats.contains(where: { $0.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed") }) { return "Widevine DRM" }
        if formats.contains(where: { $0.contains("playready") }) { return "PlayReady DRM" }
        if keys.contains(where: { $0.method == .sampleAES }) { return "SAMPLE-AES encryption" }
        if formats.contains(where: { $0 != "identity" }) { return "DRM" }
        return "an unsupported kind of encryption"
    }
}

/// Recognises that something is an HLS playlist.
public enum HLSDetector {
    private static let types: Set<String> = ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl",
                                             "audio/x-mpegurl", "application/mpegurl"]

    public static func looksLikePlaylist(url: URL) -> Bool {
        url.absoluteString.lowercased().contains("m3u8")
    }

    public static func isPlaylist(contentType: String?) -> Bool {
        guard let type = contentType?.split(separator: ";").first else { return false }
        return types.contains(type.trimmingCharacters(in: .whitespaces).lowercased())
    }

    public static func isPlaylist(start: Data) -> Bool {
        var bytes = start.prefix(16)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        return bytes.starts(with: Array("#EXTM3U".utf8))
    }
}
