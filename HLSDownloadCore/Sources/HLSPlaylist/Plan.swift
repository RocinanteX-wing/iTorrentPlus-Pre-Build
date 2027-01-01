import Foundation

public enum QualityChoice: Equatable, Sendable {
    /// The best quality that can be saved as a video file without re-encoding.
    case automatic
    case highest
    case lowest
    /// The quality closest to this picture height, e.g. 720.
    case height(Int)
}

/// Everything to fetch for one download.
public struct HLSPlan: Equatable, Sendable {
    public struct Track: Equatable, Sendable {
        /// Nil for the variant's own track.
        public var rendition: Rendition?
        public var playlist: MediaPlaylist
    }

    /// Nil when the address was a media playlist, which has only one quality.
    public var variant: Variant?
    public var video: Track
    /// Sound kept apart from the picture.
    public var audio: Track?
    public var subtitles: [Track]

    public var duration: Double { video.playlist.duration }
    public var segmentCount: Int { ([video, audio].compactMap { $0 } + subtitles).reduce(0) { $0 + $1.playlist.segments.count } }
    /// From the announced bit rate; the real size is only known at the end.
    public var estimatedBytes: Int64? {
        guard let variant else { return nil }
        let bytes = Double(variant.averageBandwidth ?? variant.bandwidth) / 8 * duration
        return Int64(exactly: bytes.rounded(.down))     // nil for an absurd announcement
    }
}

/// Chooses what to download from a master playlist, and checks it.
public enum HLSPlanner {
    private static let copyable = ["avc1", "avc3", "hvc1", "hev1", "mp4v", "mp4a", "ac-3", "ec-3"]
    private static let subtitleCodecs = ["wvtt", "stpp"]
    private static let audioCodecs = ["mp4a", "ac-3", "ec-3", "opus", "flac", "alac"]

    /// Can the streams be put into an MP4 file as they are? Unknown when the playlist does not say: assumed yes.
    public static func canBeCopied(_ variant: Variant) -> Bool {
        variant.codecs.allSatisfy { codec in
            (copyable + subtitleCodecs).contains { codec.lowercased().hasPrefix($0) }
        }
    }

    static func isAudioOnly(_ variant: Variant) -> Bool {
        variant.resolution == nil && !variant.codecs.isEmpty
            && variant.codecs.allSatisfy { codec in audioCodecs.contains { codec.lowercased().hasPrefix($0) } }
    }

    /// The qualities to offer, best first. Sound-only entries are left out when there is picture to choose.
    public static func options(in master: MasterPlaylist) -> [Variant] {
        let withPicture = master.variants.filter { !isAudioOnly($0) }
        return (withPicture.isEmpty ? master.variants : withPicture).sorted {
            ($0.bandwidth, $0.resolution?.height ?? 0) > ($1.bandwidth, $1.resolution?.height ?? 0)
        }
    }

    public static func select(_ choice: QualityChoice, in master: MasterPlaylist) -> Variant? {
        let options = options(in: master)
        switch choice {
        case .automatic: return options.first(where: canBeCopied) ?? options.first
        case .highest: return options.first
        case .lowest: return options.last
        case .height(let wanted):
            // Closest height; between equals the better one, which comes first.
            return options.min { abs(($0.resolution?.height ?? 0) - wanted) < abs(($1.resolution?.height ?? 0) - wanted) }
        }
    }

    /// The separate sound track of a variant: the preferred language, else the default one, else the first.
    public static func audio(for variant: Variant, in master: MasterPlaylist, preferredLanguage: String? = nil) -> Rendition? {
        guard let group = variant.audioGroup else { return nil }
        let tracks = master.renditions.filter { $0.type == .audio && $0.groupID == group }
        return tracks.first { matches($0, preferredLanguage) }
            ?? tracks.first(where: \.isDefault) ?? tracks.first(where: \.autoselect) ?? tracks.first
    }

    /// The subtitle tracks of a variant that are files of their own.
    public static func subtitles(for variant: Variant, in master: MasterPlaylist) -> [Rendition] {
        guard let group = variant.subtitleGroup else { return [] }
        return master.renditions.filter { $0.type == .subtitles && $0.groupID == group && $0.url != nil }
    }

    private static func matches(_ rendition: Rendition, _ language: String?) -> Bool {
        guard let wanted = language?.lowercased().split(separator: "-").first,
              let has = rendition.language?.lowercased().split(separator: "-").first else { return false }
        return wanted == has
    }

    /// Checks the fetched media playlists and puts the plan together. The picture and the sound must both be downloadable;
    /// a subtitle track that is not is left out.
    public static func plan(variant: Variant?, video: MediaPlaylist, audio: (Rendition, MediaPlaylist)? = nil,
                            subtitles: [(Rendition, MediaPlaylist)] = []) -> Result<HLSPlan, StreamVerdict> {
        for playlist in [video, audio?.1].compactMap({ $0 }) {
            let verdict = StreamVerdict.of(playlist)
            if verdict != .vod { return .failure(verdict) }
        }
        return .success(HLSPlan(
            variant: variant,
            video: HLSPlan.Track(rendition: nil, playlist: video),
            audio: audio.map { HLSPlan.Track(rendition: $0.0, playlist: $0.1) },
            subtitles: subtitles.filter { StreamVerdict.of($0.1) == .vod }.map { HLSPlan.Track(rendition: $0.0, playlist: $0.1) }))
    }
}
