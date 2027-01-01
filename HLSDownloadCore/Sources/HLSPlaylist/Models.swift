import Foundation

public struct Resolution: Equatable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
}

/// One quality of a stream (`EXT-X-STREAM-INF`).
public struct Variant: Equatable, Sendable {
    public var url: URL
    /// Peak bits per second.
    public var bandwidth: Int
    public var averageBandwidth: Int?
    public var resolution: Resolution?
    public var codecs: [String]
    public var frameRate: Double?
    public var audioGroup: String?
    public var subtitleGroup: String?
}

public enum RenditionType: String, Sendable {
    case audio = "AUDIO", video = "VIDEO", subtitles = "SUBTITLES", closedCaptions = "CLOSED-CAPTIONS"
}

/// An alternative track (`EXT-X-MEDIA`), e.g. one language of the sound.
public struct Rendition: Equatable, Sendable {
    public var type: RenditionType
    public var groupID: String
    public var name: String
    public var language: String?
    /// Nil when the track is carried inside the variant's own segments.
    public var url: URL?
    public var isDefault: Bool
    public var autoselect: Bool
    public var forced: Bool
    public var channels: String?
}

public struct ByteRange: Equatable, Sendable {
    public var offset: Int64
    public var length: Int64
    public init(offset: Int64, length: Int64) { self.offset = offset; self.length = length }
}

public struct EncryptionKey: Equatable, Sendable {
    public enum Method: Equatable, Sendable { case aes128, sampleAES, other(String) }
    public var method: Method
    public var url: URL?
    /// Nil: the initialisation vector is the segment's media sequence number.
    public var iv: Data?
    /// "identity" (a plain key file) unless the playlist names a key system.
    public var keyFormat: String
}

/// The header of fragmented MP4 streams (`EXT-X-MAP`).
public struct InitSection: Equatable, Sendable {
    public var url: URL
    public var byteRange: ByteRange?
    public var keys: [EncryptionKey]
}

public struct Segment: Equatable, Sendable {
    /// Media sequence number.
    public var sequence: Int
    public var url: URL
    public var duration: Double
    public var byteRange: ByteRange?
    public var discontinuity: Bool
    public var isGap: Bool
    /// The keys in force, empty for a clear segment. Several when one segment is offered for several key systems.
    public var keys: [EncryptionKey]
    public var initSection: InitSection?
}

/// The list of segments of one track.
public struct MediaPlaylist: Equatable, Sendable {
    public enum Kind: String, Sendable { case vod = "VOD", event = "EVENT" }
    public var url: URL
    public var version: Int
    public var targetDuration: Int
    public var mediaSequence: Int
    public var kind: Kind?
    public var hasEndList: Bool
    public var iFramesOnly: Bool
    public var segments: [Segment]

    public var duration: Double { segments.reduce(0) { $0 + $1.duration } }
}

/// The list of qualities and tracks of a stream.
public struct MasterPlaylist: Equatable, Sendable {
    public var url: URL
    public var variants: [Variant]
    public var renditions: [Rendition]
    public var sessionKeys: [EncryptionKey]
}

public enum Playlist: Equatable, Sendable {
    case master(MasterPlaylist)
    case media(MediaPlaylist)
}
