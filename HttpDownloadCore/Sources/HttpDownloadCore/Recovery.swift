import Foundation
import DownloadSupport

public struct LiveChunkKey: Hashable, Sendable {
    public var id: UUID
    public var index: Int
    public init(id: UUID, index: Int) { self.id = id; self.index = index }
}

public enum RecoveryAction: Equatable, Sendable {
    case none
    /// Chunks remain: schedule the item again.
    case resume
    /// Every byte is there: finish the download.
    case assemble
}

public struct RecoveryReport: Sendable, Equatable {
    public var records: [HttpDownloadRecord]
    public var actions: [UUID: RecoveryAction]
}

/// Pure reconciliation of what was persisted with what is on disk after a relaunch. No I/O happens here, so it can be
/// tested exhaustively.
public enum RecoveryPlanner {
    /// - Parameters:
    ///   - partLength: size of a part file left by an earlier version of the app, if there is one.
    ///   - hasFile: whether the record's own file (`targetFilename`) is still on disk.
    public static func reconcile(records: [HttpDownloadRecord], partLength: (UUID, Int) -> Int64?,
                                 hasFile: (HttpDownloadRecord) -> Bool = { _ in true }, autoResume: Bool) -> RecoveryReport {
        var out: [HttpDownloadRecord] = []
        var actions: [UUID: RecoveryAction] = [:]

        for var r in records {
            if r.status == .completed {
                // Finished: there is nothing to repair. Normalising here would reset chunks and show 0 bytes.
                out.append(r); actions[r.id] = RecoveryAction.none
                continue
            }
            // Nothing keeps running while the app is not: what was in flight has to be asked for again.
            r.chunks = normalise(r, partLength: partLength, hasFile: hasFile)
            if r.targetFilename != nil, !hasFile(r) { r.targetFilename = nil }

            switch r.status {
            case .completed, .failed, .needsAttention, .paused:
                actions[r.id] = RecoveryAction.none
            case .queued:
                actions[r.id] = r.chunks.isEmpty ? RecoveryAction.none : RecoveryAction.resume
            case .probing, .downloading, .retrying, .assembling:
                if r.allChunksDone {
                    r.status = .assembling
                    actions[r.id] = .assemble
                } else {
                    r.status = autoResume ? .queued : .paused
                    actions[r.id] = autoResume ? .resume : RecoveryAction.none
                }
            }
            out.append(r)
        }
        return RecoveryReport(records: out, actions: actions)
    }

    private static func normalise(_ r: HttpDownloadRecord, partLength: (UUID, Int) -> Int64?,
                                  hasFile: (HttpDownloadRecord) -> Bool) -> [ChunkState] {
        let ownFile = r.targetFilename != nil
        let fileIsGone = ownFile && !hasFile(r)
        return r.chunks.map { chunk in
            var c = chunk
            // A whole part file left by an earlier version. The manager moves it into the download's file.
            let hasWholePart: Bool = {
                guard let length = partLength(r.id, c.index) else { return false }
                if let expected = c.length { return length == expected }
                return length > 0 && c.phase == .done
            }()
            let keep: Bool
            switch c.phase {
            case .done: keep = fileIsGone ? false : (ownFile || hasWholePart)
            case .inFlight: keep = !fileIsGone && hasWholePart && c.length != nil
            case .pending: keep = false
            }
            c.phase = keep ? .done : .pending
            c.bytesReceived = keep ? (c.length ?? c.bytesReceived) : 0
            return c
        }
    }
}
