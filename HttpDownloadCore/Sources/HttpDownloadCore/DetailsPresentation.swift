import Foundation
import DownloadSupport

// Pure rules for the details screen, the settings screen and the Live Activity, kept here so they can be tested.

// MARK: - Status rules

public extension UnifiedStatus {
    /// Same rule as `HttpDownloadManager.retry`: only failed and attention-needing downloads can be retried.
    var httpCanRetry: Bool { self == .failed || self == .needsAttention }

    /// Which Live Activity phase a status shows, or nil if no activity should exist. An activity exists exactly while
    /// the engine is working on the download (the same moments the list calls "Downloading").
    var httpLiveActivityPhase: HttpLiveActivityPhase? {
        switch self {
        case .probing: return .fetchingMetadata
        case .downloading, .retrying: return .downloading
        case .assembling: return .finishing
        case .queued, .paused, .completed, .failed, .needsAttention: return nil
        }
    }
}

/// The app maps these onto the widget's existing states (fetching metadata / downloading / checking files).
public enum HttpLiveActivityPhase: Equatable, Sendable {
    case fetchingMetadata
    case downloading
    case finishing
}

// MARK: - Numbers that are safe to show

public extension DownloadStatistics {
    /// Current speed in whole bytes per second; never negative, never crashes on NaN or infinity.
    var displaySpeed: UInt64 { Self.whole(currentSpeed) }

    /// Time left in whole seconds, or nil when unknown, not finite, or longer than 100 days (not a useful estimate).
    var displayETA: UInt64? {
        guard let eta, eta.isFinite, eta >= 0, eta < 8_640_000 else { return nil }
        return Self.whole(eta)
    }

    static func whole(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0 else { return 0 }
        return value >= Double(UInt64.max) ? UInt64.max : UInt64(value.rounded())
    }
}

// MARK: - Segmented progress

public extension HttpDownloadRecord {
    /// One value from 0 to 1 per segment for the details screen's segmented bar. Chunk lists longer than `maxSegments`
    /// are averaged into that many segments, weighted by bytes. A download without chunks shows its overall fraction.
    func segmentProgress(maxSegments: Int = 200) -> [Double] {
        let limit = max(1, maxSegments)
        guard !chunks.isEmpty else { return [status == .completed ? 1 : (fractionCompleted ?? 0)] }

        let parts: [(weight: Double, value: Double)] = chunks.map { chunk in
            guard let length = chunk.length, length > 0 else { return (1, chunk.phase == .done ? 1 : 0) }   // size not known
            let value = chunk.phase == .done ? 1 : min(1, max(0, Double(chunk.bytesReceived) / Double(length)))
            return (Double(length), value)
        }
        guard parts.count > limit else { return parts.map(\.value) }

        var result: [Double] = []
        for bucket in 0..<limit {
            let low = parts.count * bucket / limit
            let high = bucket == limit - 1 ? parts.count : max(low + 1, parts.count * (bucket + 1) / limit)
            let slice = parts[low..<high]
            let weight = slice.reduce(0) { $0 + $1.weight }
            result.append(weight > 0 ? slice.reduce(0) { $0 + $1.weight * $1.value } / weight : 0)
        }
        return result
    }
}

// MARK: - Settings choices

public enum HttpSettingsChoices {
    /// Connections per download offered in the settings and in the details screen.
    public static let connectionsPerDownload: [Int] = [1, 2, 4, 6, 8, 12, 16]
    /// How many downloads may run at the same time.
    public static let simultaneousDownloads: [Int] = [1, 2, 3, 4, 5, 6, 8]
}

// MARK: - Live Activity planning

public enum HttpLiveActivityAction: Equatable, Sendable {
    case start(UUID)
    case update(UUID)
    /// The key is the activity's identity (`UUID.uuidString` for HTTP downloads).
    case end(String)
}

public enum HttpLiveActivityPlanner {
    /// Decides what to do with the activities of HTTP downloads. `existing` holds the identities of all activities that are
    /// currently shown; those that are not a UUID belong to torrents and are never touched.
    public static func plan(records: [HttpDownloadRecord], existing: Set<String>) -> [HttpLiveActivityAction] {
        var actions: [HttpLiveActivityAction] = []
        var known = Set<String>()
        for record in records {
            let key = record.id.uuidString
            known.insert(key)
            let shown = existing.contains(key)
            if record.status.httpLiveActivityPhase != nil {
                actions.append(shown ? .update(record.id) : .start(record.id))
            } else if shown {
                actions.append(.end(key))
            }
        }
        // Downloads that no longer exist (removed): their activities must go too.
        for key in existing.sorted() where !known.contains(key) && UUID(uuidString: key) != nil {
            actions.append(.end(key))
        }
        return actions
    }
}
