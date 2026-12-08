import Foundation

/// What a pasted or opened link is, decided from its text alone (no network access).
public enum LinkKind: Equatable, Sendable {
    /// `magnet:?...` - handled by the torrent engine.
    case magnet
    /// An `http(s)` URL whose path ends in `.torrent` - fetched as a torrent file by the torrent engine.
    case torrentFileURL
    /// Any other `http(s)` URL. It is a normal file download unless the server says it is a torrent file
    /// (see `LinkClassifier.isTorrentContentType`), which only a probe can tell.
    case httpURL
    case unsupported(UnsupportedLinkReason)
}

public enum UnsupportedLinkReason: String, Equatable, Sendable {
    /// Not a link at all, or a link without a host.
    case invalid
    /// A valid URL with a scheme that none of the engines handles (ftp, file, data, ...).
    case scheme
}

/// Pure functions that turn free text into links and links into a `LinkKind`.
public enum LinkClassifier {
    /// Characters that often cling to a pasted link: quotes, angle brackets and list punctuation.
    private static let clinging = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "<>\"'\u{201C}\u{201D}\u{2018}\u{2019},;"))

    /// Splits free text on whitespace and newlines, trims quotes and brackets from both ends of every piece,
    /// drops empty pieces and exact duplicates, and keeps the order in which the links were written.
    public static func extractLinks(from text: String) -> [String] {
        var seen = Set<String>()
        var links: [String] = []
        for piece in text.split(whereSeparator: { $0.isWhitespace }) {
            let link = String(piece).trimmingCharacters(in: clinging)
            guard !link.isEmpty, seen.insert(link).inserted else { continue }
            links.append(link)
        }
        return links
    }

    public static func classify(_ link: String) -> LinkKind {
        let text = link.trimmingCharacters(in: clinging)
        guard !text.isEmpty else { return .unsupported(.invalid) }

        let lowered = text.lowercased()
        if lowered.hasPrefix("magnet:") {
            return lowered.hasPrefix("magnet:?") && lowered.count > "magnet:?".count ? .magnet : .unsupported(.invalid)
        }

        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return .unsupported(.invalid) }
        guard scheme == "http" || scheme == "https" else { return .unsupported(.scheme) }
        guard let host = url.host, !host.isEmpty else { return .unsupported(.invalid) }
        return url.path.lowercased().hasSuffix(".torrent") ? .torrentFileURL : .httpURL
    }

    /// The URL of an `http(s)` link (`.torrentFileURL` or `.httpURL`), nil for everything else.
    public static func httpURL(from link: String) -> URL? {
        switch classify(link) {
        case .torrentFileURL, .httpURL:
            return URL(string: link.trimmingCharacters(in: clinging))
        default:
            return nil
        }
    }

    /// True for `application/x-bittorrent` (with or without parameters), in any letter case.
    public static func isTorrentContentType(_ contentType: String?) -> Bool {
        guard let contentType else { return false }
        return contentType.lowercased().contains("bittorrent")
    }

    /// What a probe answer says about a link that `classify` could not decide.
    public static func outcome(of probe: ProbeResult) -> LinkProbeOutcome {
        isTorrentContentType(probe.contentType) ? .torrent : .notTorrent
    }
}

/// The result of asking the server what an ambiguous `http(s)` link points to.
public enum LinkProbeOutcome: Equatable, Sendable {
    /// The server announces a torrent file.
    case torrent
    /// The server answered and it is not a torrent file.
    case notTorrent
    /// No usable answer (offline, timeout, error status). The link is then treated as a file download, and the
    /// download engine shows the failure in the list.
    case unknown
}
