import Foundation
import DownloadSupport

/// Decides when the app should say "a download has finished" (a notification), from successive snapshots of the queue.
public enum HttpCompletionDetector {
    public static func statuses(of records: [HttpDownloadRecord]) -> [UUID: UnifiedStatus] {
        Dictionary(records.map { ($0.id, $0.status) }, uniquingKeysWith: { _, last in last })
    }

    /// The downloads that were not finished the last time we looked and are now. Downloads we have not seen before are
    /// never reported (after a relaunch the queue is loaded with downloads that finished long ago).
    public static func newlyCompleted(previous: [UUID: UnifiedStatus], records: [HttpDownloadRecord]) -> [HttpDownloadRecord] {
        records.filter { record in
            guard record.status == .completed, let before = previous[record.id] else { return false }
            return before != .completed
        }
    }
}
