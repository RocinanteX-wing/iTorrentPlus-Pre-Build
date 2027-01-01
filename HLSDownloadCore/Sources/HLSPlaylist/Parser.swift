import Foundation

public enum PlaylistError: Error, Equatable, Sendable {
    case notAPlaylist
    /// Tags of a master and of a media playlist in one file.
    case mixedPlaylist
    case missingTargetDuration
    /// `EXT-X-DEFINE` variables are not handled; guessing would fetch wrong addresses.
    case usesVariables
    case malformed(line: Int, reason: String)
}

/// Reads an M3U8 playlist (RFC 8216). Unknown tags and comments are skipped. Addresses are made absolute; segments,
/// variants and tracks must be http or https, so that a playlist cannot point the app at its own files.
public enum PlaylistParser {
    public static func parse(_ data: Data, url: URL) throws -> Playlist {
        guard let text = String(data: data, encoding: .utf8) else { throw PlaylistError.notAPlaylist }
        return try parse(text, url: url)
    }

    public static func parse(_ text: String, url: URL) throws -> Playlist {
        var parser = State(base: url)
        var started = false
        var number = 0
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            number += 1
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
            if line.isEmpty { continue }
            if !started {
                guard line == "#EXTM3U" else { throw PlaylistError.notAPlaylist }
                started = true
                continue
            }
            if line.hasPrefix("#EXT") {
                try parser.tag(line, number)
            } else if !line.hasPrefix("#") {
                try parser.address(line, number)
            }
        }
        guard started else { throw PlaylistError.notAPlaylist }
        return try parser.result()
    }

    /// `NAME=value,NAME="quoted, with commas"`.
    static func attributes(_ list: Substring) -> [String: String] {
        var result: [String: String] = [:]
        var rest = list
        while let equals = rest.firstIndex(of: "=") {
            let name = rest[..<equals].trimmingCharacters(in: .whitespaces)
            rest = rest[rest.index(after: equals)...]
            let value: Substring
            if rest.first == "\"" {
                rest = rest.dropFirst()
                let end = rest.firstIndex(of: "\"") ?? rest.endIndex
                value = rest[..<end]
                rest = rest[end...].dropFirst()
                rest = rest.drop { $0 != "," }.dropFirst()
            } else {
                let end = rest.firstIndex(of: ",") ?? rest.endIndex
                value = rest[..<end]
                rest = rest[end...].dropFirst()
            }
            result[name] = String(value)
        }
        return result
    }

    private struct State {
        let base: URL
        var sawMaster = false, sawMedia = false

        var variants: [Variant] = []
        var renditions: [Rendition] = []
        var sessionKeys: [EncryptionKey] = []
        var pendingVariant: [String: String]?

        var segments: [Segment] = []
        var version = 1
        var targetDuration: Int?
        var mediaSequence = 0
        var kind: MediaPlaylist.Kind?
        var endList = false
        var iFramesOnly = false
        var keys: [EncryptionKey] = []
        var initSection: InitSection?
        var duration: Double?
        var range: (length: Int64, offset: Int64?)?
        var discontinuity = false
        var gap = false
        /// Where the previous byte range ended, per file: a range without an offset continues there.
        var rangeEnd: [URL: Int64] = [:]

        mutating func tag(_ line: String, _ number: Int) throws {
            let colon = line.firstIndex(of: ":")
            let name = colon.map { String(line[..<$0]) } ?? line
            let value: Substring = colon.map { line[line.index(after: $0)...] } ?? ""
            func fail(_ reason: String) -> PlaylistError { .malformed(line: number, reason: reason) }

            switch name {
            case "#EXT-X-VERSION":
                version = Int(value) ?? 1
            case "#EXT-X-DEFINE":
                throw PlaylistError.usesVariables

            // Master playlist
            case "#EXT-X-STREAM-INF":
                sawMaster = true
                pendingVariant = PlaylistParser.attributes(value)
            case "#EXT-X-MEDIA":
                sawMaster = true
                let a = PlaylistParser.attributes(value)
                // A kind of track this version does not know is not an error.
                guard let type = a["TYPE"].flatMap(RenditionType.init(rawValue:)) else { return }
                guard let group = a["GROUP-ID"], let title = a["NAME"] else { throw fail("a track needs GROUP-ID and NAME") }
                renditions.append(Rendition(
                    type: type, groupID: group, name: title, language: a["LANGUAGE"],
                    url: try a["URI"].map { try webAddress($0, number) },
                    isDefault: a["DEFAULT"] == "YES", autoselect: a["AUTOSELECT"] == "YES", forced: a["FORCED"] == "YES",
                    channels: a["CHANNELS"]))
            case "#EXT-X-SESSION-KEY":
                sawMaster = true
                if let key = try key(PlaylistParser.attributes(value), number) { sessionKeys.append(key) }
            case "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-SESSION-DATA":
                sawMaster = true

            // Media playlist
            case "#EXT-X-TARGETDURATION":
                sawMedia = true
                guard let seconds = Int(value), seconds >= 0 else { throw fail("bad target duration") }
                targetDuration = seconds
            case "#EXT-X-MEDIA-SEQUENCE":
                sawMedia = true
                guard segments.isEmpty, let first = Int(value), first >= 0, first < Int.max / 2 else { throw fail("bad or late media sequence") }
                mediaSequence = first
            case "#EXT-X-PLAYLIST-TYPE":
                sawMedia = true
                kind = MediaPlaylist.Kind(rawValue: String(value))
            case "#EXT-X-ENDLIST":
                sawMedia = true
                endList = true
            case "#EXT-X-I-FRAMES-ONLY":
                sawMedia = true
                iFramesOnly = true
            case "#EXTINF":
                sawMedia = true
                let seconds = value.prefix { $0 != "," }.trimmingCharacters(in: .whitespaces)
                guard let parsed = Double(seconds), parsed >= 0, parsed.isFinite else { throw fail("bad segment duration") }
                duration = parsed
            case "#EXT-X-BYTERANGE":
                sawMedia = true
                guard let parsed = Self.byteRange(value) else { throw fail("bad byte range") }
                range = parsed
            case "#EXT-X-DISCONTINUITY":
                sawMedia = true
                discontinuity = true
            case "#EXT-X-GAP":
                sawMedia = true
                gap = true
            case "#EXT-X-KEY":
                sawMedia = true
                let a = PlaylistParser.attributes(value)
                if a["METHOD"] == "NONE" {
                    keys = []
                } else if let new = try key(a, number) {
                    keys.removeAll { $0.keyFormat == new.keyFormat }
                    keys.append(new)
                }
            case "#EXT-X-MAP":
                sawMedia = true
                let a = PlaylistParser.attributes(value)
                guard let uri = a["URI"] else { throw fail("a map needs URI") }
                var bytes: ByteRange?
                if let text = a["BYTERANGE"] {
                    guard let parsed = Self.byteRange(Substring(text)) else { throw fail("bad byte range") }
                    bytes = ByteRange(offset: parsed.offset ?? 0, length: parsed.length)
                }
                initSection = InitSection(url: try webAddress(uri, number), byteRange: bytes, keys: keys)
            default:
                break
            }
        }

        mutating func address(_ line: String, _ number: Int) throws {
            if let a = pendingVariant {
                pendingVariant = nil
                guard let bandwidth = a["BANDWIDTH"].flatMap({ Int($0) }) else {
                    throw PlaylistError.malformed(line: number, reason: "a variant needs BANDWIDTH")
                }
                let size = a["RESOLUTION"]?.split(separator: "x").compactMap { Int($0) }
                variants.append(Variant(
                    url: try webAddress(line, number), bandwidth: bandwidth,
                    averageBandwidth: a["AVERAGE-BANDWIDTH"].flatMap { Int($0) },
                    resolution: size?.count == 2 ? Resolution(width: size![0], height: size![1]) : nil,
                    codecs: a["CODECS"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? [],
                    frameRate: a["FRAME-RATE"].flatMap { Double($0) },
                    audioGroup: a["AUDIO"], subtitleGroup: a["SUBTITLES"]))
                return
            }
            guard let seconds = duration else {
                throw PlaylistError.malformed(line: number, reason: "an address without #EXTINF or #EXT-X-STREAM-INF")
            }
            let url = try webAddress(line, number)
            var bytes: ByteRange?
            if let range {
                guard let offset = range.offset ?? rangeEnd[url] else {
                    throw PlaylistError.malformed(line: number, reason: "a byte range without a start")
                }
                let (end, overflow) = offset.addingReportingOverflow(range.length)
                guard !overflow else { throw PlaylistError.malformed(line: number, reason: "byte range too large") }
                bytes = ByteRange(offset: offset, length: range.length)
                rangeEnd[url] = end
            }
            segments.append(Segment(sequence: mediaSequence + segments.count, url: url, duration: seconds, byteRange: bytes,
                                    discontinuity: discontinuity, isGap: gap, keys: keys, initSection: initSection))
            duration = nil
            range = nil
            discontinuity = false
            gap = false
        }

        func result() throws -> Playlist {
            if sawMaster, sawMedia { throw PlaylistError.mixedPlaylist }
            if sawMaster {
                return .master(MasterPlaylist(url: base, variants: variants, renditions: renditions, sessionKeys: sessionKeys))
            }
            guard let targetDuration else { throw PlaylistError.missingTargetDuration }
            return .media(MediaPlaylist(url: base, version: version, targetDuration: targetDuration, mediaSequence: mediaSequence,
                                        kind: kind, hasEndList: endList, iFramesOnly: iFramesOnly, segments: segments))
        }

        // MARK: values

        private func resolve(_ text: String) -> URL? {
            if let url = URL(string: text, relativeTo: base) { return url.absoluteURL }
            var allowed = CharacterSet.urlQueryAllowed
            allowed.insert(charactersIn: "#%")
            return text.addingPercentEncoding(withAllowedCharacters: allowed)
                .flatMap { URL(string: $0, relativeTo: base) }?.absoluteURL
        }

        private func webAddress(_ text: String, _ number: Int) throws -> URL {
            guard let url = resolve(text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host?.isEmpty == false else {
                throw PlaylistError.malformed(line: number, reason: "not a web address")
            }
            return url
        }

        private func key(_ a: [String: String], _ number: Int) throws -> EncryptionKey? {
            guard let method = a["METHOD"] else { throw PlaylistError.malformed(line: number, reason: "a key needs METHOD") }
            if method == "NONE" { return nil }
            var iv: Data?
            if let text = a["IV"] {
                guard let parsed = Self.hexData(text), parsed.count == 16 else {
                    throw PlaylistError.malformed(line: number, reason: "bad initialisation vector")
                }
                iv = parsed
            }
            let kind: EncryptionKey.Method = method == "AES-128" ? .aes128 : method.hasPrefix("SAMPLE-AES") ? .sampleAES : .other(method)
            // Key addresses may use other schemes (FairPlay's skd:), which the interpreter needs to see.
            return EncryptionKey(method: kind, url: a["URI"].flatMap(resolve), iv: iv, keyFormat: a["KEYFORMAT"] ?? "identity")
        }

        private static func byteRange(_ text: Substring) -> (length: Int64, offset: Int64?)? {
            let parts = text.split(separator: "@", omittingEmptySubsequences: false)
            guard let first = parts.first, let length = Int64(first), length > 0, parts.count <= 2 else { return nil }
            if parts.count == 1 { return (length, nil) }
            guard let offset = Int64(parts[1]), offset >= 0 else { return nil }
            return (length, offset)
        }

        private static func hexData(_ text: String) -> Data? {
            guard text.hasPrefix("0x") || text.hasPrefix("0X") else { return nil }
            var digits = Array(text.dropFirst(2))
            if digits.count % 2 != 0 { digits.insert("0", at: 0) }
            var data = Data()
            for i in stride(from: 0, to: digits.count, by: 2) {
                guard let byte = UInt8(String(digits[i...i + 1]), radix: 16) else { return nil }
                data.append(byte)
            }
            return data
        }
    }
}
