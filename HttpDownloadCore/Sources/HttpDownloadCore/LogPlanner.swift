import DownloadSupport
import Foundation

public struct HttpLogEvent: Equatable, Sendable {
    public let level: LogLevel
    public let message: String
    /// Joining a file is where memory matters: the app adds its footprint to these lines.
    public let wantsMemory: Bool
}

/// Turns successive snapshots of the HTTP queue into log lines: what was added, every change of state with its reason,
/// retries, errors and removals. Progress is not logged.
public struct HttpLogPlanner {
    private struct Seen {
        var name: String
        var status: UnifiedStatus
        var retries: Int
        var error: String?
        var detailsLogged: Bool
    }

    private let startedAt: Date
    private var seen: [UUID: Seen] = [:]

    public init(startedAt: Date = Date()) { self.startedAt = startedAt }

    public mutating func events(for records: [HttpDownloadRecord]) -> [HttpLogEvent] {
        var events: [HttpLogEvent] = []
        func add(_ level: LogLevel, _ message: String, memory: Bool = false) {
            events.append(HttpLogEvent(level: level, message: message, wantsMemory: memory))
        }

        for record in records {
            let name = record.filename
            var entry = Seen(name: name, status: record.status, retries: record.retryCount, error: record.lastError,
                             detailsLogged: record.acceptsRanges != nil)
            if let before = seen[record.id] {
                if before.status != record.status {
                    let level: LogLevel
                    switch record.status {
                    case .failed, .needsAttention: level = .error
                    case .retrying: level = .warning
                    case .queued, .probing: level = .debug
                    default: level = .info
                    }
                    var text = "\(name): \(before.status.rawValue) -> \(record.status.rawValue)"
                    var memory = false
                    switch record.status {
                    case .retrying, .failed, .needsAttention:
                        if let attention = record.attention { text += " (\(attention.rawValue))" }
                        if let error = record.lastError { text += ": \(error)" }
                    case .assembling:
                        text += ", saving \(Self.size(record)) from \(record.chunks.count) part(s)"
                        memory = true
                    case .completed:
                        text += ", \(Self.size(record))"
                        if let began = record.startedAt, let ended = record.completedAt {
                            text += " in \(Int(ended.timeIntervalSince(began))) s"
                        }
                        memory = true
                    default:
                        break
                    }
                    add(level, text, memory: memory)
                } else if record.retryCount > before.retries {
                    add(.warning, "\(name): retry \(record.retryCount)" + (record.lastError.map { ": \($0)" } ?? ""))
                } else if let error = record.lastError, error != before.error {
                    add(.warning, "\(name): \(error)")
                }
                if !before.detailsLogged, record.acceptsRanges != nil { add(.info, Self.details(record)) }
                entry.detailsLogged = before.detailsLogged || entry.detailsLogged
            } else if record.createdAt >= startedAt {
                add(.info, "Added \(name) from \(record.originalURL.absoluteString)")
                if entry.detailsLogged { add(.info, Self.details(record)) }
            } else {
                // Loaded from the saved queue. Finished ones are of little interest.
                add(record.status == .completed ? .debug : .info,
                    "In the queue: \(name), \(record.status.rawValue), \(Self.size(record))"
                        + (record.lastError.map { ": \($0)" } ?? ""))
            }
            seen[record.id] = entry
        }

        let present = Set(records.map(\.id))
        for (id, entry) in seen where !present.contains(id) {
            add(.info, "Removed \(entry.name) (was \(entry.status.rawValue))")
            seen[id] = nil
        }
        return events
    }

    private static func size(_ record: HttpDownloadRecord) -> String {
        record.totalBytes.map { "\($0) bytes" } ?? "size unknown"
    }

    private static func details(_ record: HttpDownloadRecord) -> String {
        "\(record.filename): \(size(record)), resumable \(record.acceptsRanges == true ? "yes" : "no"), "
            + "\(record.chunks.count) part(s), up to \(record.connectionCount) connection(s)"
    }
}
