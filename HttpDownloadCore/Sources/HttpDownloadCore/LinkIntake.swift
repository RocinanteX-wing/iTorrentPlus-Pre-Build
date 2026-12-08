import Foundation
import DownloadSupport

/// Thrown by the app's service wrapper when the download engine could not be set up on this device.
public enum LinkIntakeError: Error, Equatable, Sendable {
    case engineUnavailable
}

public enum LinkFailureReason: Equatable, Sendable {
    case invalid
    case unsupportedScheme
    case plainHTTPDisabled
    case engineUnavailable
    case other(String)

    public var text: String {
        switch self {
        case .invalid: return "not a valid link"
        case .unsupportedScheme: return "only http, https and magnet links are supported"
        case .plainHTTPDisabled: return "plain http:// links are turned off"
        case .engineUnavailable: return "HTTP downloads are not available on this device"
        case .other(let message): return message
        }
    }
}

public struct LinkFailure: Equatable, Sendable {
    /// Safe to show: queries and opaque path segments are masked (see `URLRedaction`).
    public var link: String
    public var reason: LinkFailureReason

    public init(link: String, reason: LinkFailureReason) {
        self.link = link
        self.reason = reason
    }
}

/// What happened to the links of one "add links" action.
public struct LinkIntakeReport: Equatable, Sendable {
    /// Number of different links found in the text.
    public var totalLinks = 0
    /// Magnet links, in the order written. Not handled here: the torrent engine owns them.
    public var magnets: [String] = []
    /// `.torrent` files on the web (by name or by the server's Content-Type). Not handled here either.
    public var torrentURLs: [URL] = []
    /// Downloads the HTTP engine accepted.
    public var added: [UUID] = []
    /// Links that were already queued (safe-to-show text).
    public var alreadyQueued: [String] = []
    public var failures: [LinkFailure] = []
    /// The caller cancelled while the links were being checked; nothing was added.
    public var wasCancelled = false

    public init() {}

    public var torrentLinkCount: Int { magnets.count + torrentURLs.count }

    /// The text of the summary alert, or nil when everything worked and the new rows speak for themselves.
    /// `skippedTorrentLinks` is how many of the torrent links the caller decided not to add.
    public func summaryMessage(skippedTorrentLinks: Int = 0, maxListed: Int = 5) -> String? {
        if totalLinks == 0 { return "No links found in the text." }

        var lines: [String] = []
        if !failures.isEmpty {
            lines.append(contentsOf: failures.prefix(maxListed).map { "\($0.link) - \($0.reason.text)" })
            if failures.count > maxListed { lines.append("... and \(failures.count - maxListed) more links that could not be added.") }
        }
        if !alreadyQueued.isEmpty {
            lines.append("Already in the list: " + alreadyQueued.prefix(maxListed).joined(separator: ", ")
                + (alreadyQueued.count > maxListed ? ", ... (\(alreadyQueued.count - maxListed) more)" : ""))
        }
        if skippedTorrentLinks > 0 {
            lines.append("\(skippedTorrentLinks) torrent link\(skippedTorrentLinks == 1 ? " was" : "s were") not added. "
                + "Add torrents one at a time (Add > Magnet or URL) or open the .torrent file.")
        }
        guard !lines.isEmpty else { return nil }
        if !added.isEmpty { lines.insert("Added \(added.count) download\(added.count == 1 ? "" : "s").", at: 0) }
        return lines.joined(separator: "\n")
    }
}

public enum LinkIntake {
    /// Reads the links in `text`, sorts them into magnets, torrent files and downloads, and queues the downloads.
    ///
    /// - `probe` asks the server what an ambiguous `http(s)` link is (several links are checked in parallel).
    /// - `add` queues one download. It runs one link at a time, in the order the links were written.
    /// - If the surrounding task is cancelled, nothing is added and the report says so.
    public static func process(
        text: String,
        maxParallelProbes: Int = 4,
        probe: @escaping @Sendable (URL) async -> LinkProbeOutcome,
        add: @escaping @Sendable (URL) async throws -> UUID
    ) async -> LinkIntakeReport {
        let links = LinkClassifier.extractLinks(from: text)
        var report = LinkIntakeReport()
        report.totalLinks = links.count

        enum Plan {
            case magnet(String)
            case torrentURL(URL)
            case http(URL, display: String)
            case failed(LinkFailure)
        }

        // 1. Decide everything that does not need the network.
        var plans: [Plan] = []
        for link in links {
            switch LinkClassifier.classify(link) {
            case .magnet:
                plans.append(.magnet(link))
            case .torrentFileURL:
                if let url = LinkClassifier.httpURL(from: link) { plans.append(.torrentURL(url)) }
                else { plans.append(.failed(.init(link: displayText(for: link), reason: .invalid))) }
            case .httpURL:
                if let url = LinkClassifier.httpURL(from: link) { plans.append(.http(url, display: displayText(for: link))) }
                else { plans.append(.failed(.init(link: displayText(for: link), reason: .invalid))) }
            case .unsupported(.scheme):
                plans.append(.failed(.init(link: displayText(for: link), reason: .unsupportedScheme)))
            case .unsupported:
                plans.append(.failed(.init(link: displayText(for: link), reason: .invalid)))
            }
        }

        // 2. Ask the server about the ambiguous ones, a few at a time.
        var outcomes: [Int: LinkProbeOutcome] = [:]
        let ambiguous: [(index: Int, url: URL)] = plans.enumerated().compactMap { index, plan in
            if case .http(let url, _) = plan { return (index, url) }
            return nil
        }
        let window = max(1, maxParallelProbes)
        var next = 0
        while next < ambiguous.count {
            if Task.isCancelled { break }
            let batch = Array(ambiguous[next ..< min(next + window, ambiguous.count)])
            await withTaskGroup(of: (Int, LinkProbeOutcome).self) { group in
                for item in batch {
                    group.addTask { (item.index, await probe(item.url)) }
                }
                for await (index, outcome) in group { outcomes[index] = outcome }
            }
            next += batch.count
        }
        if Task.isCancelled {
            report.wasCancelled = true
            return report
        }

        // 3. Apply the decisions in the order the links were written.
        for (index, plan) in plans.enumerated() {
            switch plan {
            case .magnet(let link):
                report.magnets.append(link)
            case .torrentURL(let url):
                report.torrentURLs.append(url)
            case .failed(let failure):
                report.failures.append(failure)
            case .http(let url, let display):
                if outcomes[index] == .torrent {
                    report.torrentURLs.append(url)
                    continue
                }
                do {
                    report.added.append(try await add(url))
                } catch let error as HttpDownloadError {
                    switch error {
                    case .duplicate: report.alreadyQueued.append(display)
                    case .insecureNotAllowed: report.failures.append(.init(link: display, reason: .plainHTTPDisabled))
                    case .unsupportedURL: report.failures.append(.init(link: display, reason: .invalid))
                    case .unknownDownload, .invalidState: report.failures.append(.init(link: display, reason: .other("could not be added")))
                    }
                } catch LinkIntakeError.engineUnavailable {
                    report.failures.append(.init(link: display, reason: .engineUnavailable))
                } catch {
                    report.failures.append(.init(link: display, reason: .other(URLRedaction.redactingURLs(in: error.localizedDescription))))
                }
            }
        }
        return report
    }

    /// Shows a link without anything that could be a secret: web links are redacted, other text is shortened.
    static func displayText(for link: String) -> String {
        if let url = URL(string: link), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           url.host?.isEmpty == false {
            return URLRedaction.redacted(url)
        }
        return link.count > 48 ? String(link.prefix(48)) + "..." : link
    }
}
