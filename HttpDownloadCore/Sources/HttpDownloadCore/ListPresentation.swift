import Foundation
import DownloadSupport

// Everything the app's mixed torrent/HTTP list needs to decide that is not user-interface code, kept here so it can be tested.

/// The three groups HTTP downloads share with torrents in the list's filter chips and grouped mode.
/// The app maps them onto its own torrent states ("Downloading", "Paused", "Done").
public enum HttpListGroup: Equatable, Sendable {
    case downloading
    case paused
    case finished
}

public extension UnifiedStatus {
    /// Decision for Phase 4 step 2: the engine is working -> Downloading; finished -> Done; waiting, paused, failed or
    /// needing attention -> Paused (the row's own status line says exactly which).
    var httpListGroup: HttpListGroup {
        switch self {
        case .probing, .downloading, .retrying, .assembling: return .downloading
        case .completed: return .finished
        case .queued, .paused, .failed, .needsAttention: return .paused
        }
    }

    /// Same rule as `HttpDownloadManager.pause`.
    var httpCanPause: Bool {
        self == .queued || self == .probing || self == .downloading || self == .retrying
    }

    /// Same rule as `HttpDownloadManager.resume` (retrying failed downloads belongs to a later step).
    var httpCanResume: Bool { self == .paused }
}

/// The part of a download record that decides where its row goes in the list. Progress is deliberately not part of it:
/// the list is rebuilt when this value changes, never at the engine's progress rate.
public struct HttpListEntry: Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var filename: String
    public var status: UnifiedStatus
    public var totalBytes: Int64?
    public var createdAt: Date
    public var isInsecure: Bool

    public init(id: UUID, filename: String, status: UnifiedStatus, totalBytes: Int64?, createdAt: Date, isInsecure: Bool) {
        self.id = id
        self.filename = filename
        self.status = status
        self.totalBytes = totalBytes
        self.createdAt = createdAt
        self.isInsecure = isInsecure
    }

    public init(_ record: HttpDownloadRecord) {
        self.init(id: record.id, filename: record.filename, status: record.status, totalBytes: record.totalBytes,
                  createdAt: record.createdAt, isInsecure: record.isInsecure)
    }

    public var group: HttpListGroup { status.httpListGroup }

    public var sortKey: ListSortKey {
        ListSortKey(name: filename, creationDate: createdAt, addedDate: createdAt, size: UInt64(max(0, totalBytes ?? 0)))
    }
}

public enum ListSortField: Equatable, Sendable {
    case name
    case creationDate
    case addedDate
    case size
}

/// What the list compares when it sorts torrents and HTTP downloads together.
public struct ListSortKey: Equatable, Sendable {
    public var name: String
    public var creationDate: Date
    public var addedDate: Date
    public var size: UInt64

    public init(name: String, creationDate: Date, addedDate: Date, size: UInt64) {
        self.name = name
        self.creationDate = creationDate
        self.addedDate = addedDate
        self.size = size
    }
}

public enum ListOrdering {
    /// The same ordering the torrent list has always used: names A-Z, dates newest first, sizes largest first.
    public static func precedes(_ first: ListSortKey, _ second: ListSortKey, by field: ListSortField) -> Bool {
        switch field {
        case .name: return first.name.localizedCaseInsensitiveCompare(second.name) == .orderedAscending
        case .creationDate: return first.creationDate > second.creationDate
        case .addedDate: return first.addedDate > second.addedDate
        case .size: return first.size > second.size
        }
    }
}

public extension AttentionReason {
    var userDescription: String {
        switch self {
        case .accessDenied: return "Access denied or the link has expired"
        case .authenticationRequired: return "Sign-in required"
        case .fileChanged: return "The file changed on the server"
        case .insufficientSpace: return "Not enough free space"
        case .rangeUnreliable: return "The server handles partial downloads unreliably"
        }
    }
}

public extension HttpDownloadRecord {
    /// Why a failed or attention-needing download stopped, in words for the row; nil for every other status.
    var problemDescription: String? {
        switch status {
        case .needsAttention: return attention?.userDescription ?? lastError ?? "Needs your attention"
        case .failed: return lastError ?? "The download failed"
        default: return nil
        }
    }
}
