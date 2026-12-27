//
//  Log.swift
//  iTorrent+
//

import HttpDownloadCore // re-exports DownloadSupport, where the log lives

/// Writes to the app's log. Call sites need no import: `Log.torrent.error("...")`.
struct Log {
    static let app = Log(category: .app)
    static let torrent = Log(category: .torrent)
    static let http = Log(category: .http)

    private let category: LogCategory

    func debug(_ message: String) { AppLog.store.write(.debug, category, message) }
    func info(_ message: String) { AppLog.store.write(.info, category, message) }
    func warning(_ message: String) { AppLog.store.write(.warning, category, message) }
    func error(_ message: String) { AppLog.store.write(.error, category, message) }
}
