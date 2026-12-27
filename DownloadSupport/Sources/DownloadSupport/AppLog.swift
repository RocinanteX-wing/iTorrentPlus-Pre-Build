import Foundation

public enum LogLevel: String, CaseIterable, Sendable {
    case debug = "Debug", info = "Info", warning = "Warn", error = "Error"
}

public enum LogCategory: String, CaseIterable, Sendable {
    case app = "App", torrent = "Torrent", http = "HTTP"
}

public struct LogEntry: Identifiable, Equatable, Sendable {
    /// Position in the log, oldest first.
    public let id: Int
    /// `yyyy-MM-dd HH:mm:ss.SSS`, local time.
    public let time: String
    public let level: LogLevel
    public let category: LogCategory
    public var message: String

    public var line: String { "\(time) [\(level.rawValue)] [\(category.rawValue)] \(message)" }
}

public struct LogFilter: Equatable, Sendable {
    public var level: LogLevel?
    public var category: LogCategory?
    public var text: String

    public init(level: LogLevel? = nil, category: LogCategory? = nil, text: String = "") {
        self.level = level
        self.category = category
        self.text = text
    }

    public func apply(_ entries: [LogEntry]) -> [LogEntry] {
        let needle = text.trimmingCharacters(in: .whitespaces)
        return entries.filter { entry in
            (level == nil || entry.level == level)
                && (category == nil || entry.category == category)
                && (needle.isEmpty || entry.message.range(of: needle, options: .caseInsensitive) != nil)
        }
    }
}

/// The app's log, kept on disk so that it is still there after a crash. Two files at most: when the current one is full it
/// becomes the previous one. Every message is scrubbed of secrets (`LogSanitizer`) before it is written.
///
/// Writes are synchronous: a line that has been logged is with the system even if the app dies on the next instruction.
public final class LogStore: @unchecked Sendable {
    /// Marks the second and later lines of a message.
    private static let continuation = "    "
    private static let timeLength = 23

    private let current: URL
    private let previous: URL
    private let maxFileBytes: Int
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private let formatter = DateFormatter()

    public init(directory: URL, maxFileBytes: Int = 1_000_000, now: @escaping @Sendable () -> Date = { Date() }) {
        current = directory.appendingPathComponent("app.log")
        previous = directory.appendingPathComponent("app.previous.log")
        self.maxFileBytes = maxFileBytes
        self.now = now
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func write(_ level: LogLevel, _ category: LogCategory, _ message: String) {
        let lines = LogSanitizer.scrub(message).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let body = lines.joined(separator: "\n" + Self.continuation)
        lock.lock()
        defer { lock.unlock() }
        let text = "\(formatter.string(from: now())) [\(level.rawValue)] [\(category.rawValue)] \(body)\n"
        append(Data(text.utf8))
    }

    /// Everything that is stored, oldest first.
    public func entries() -> [LogEntry] {
        var result: [LogEntry] = []
        for line in rawText().split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(Self.continuation), !result.isEmpty {
                result[result.count - 1].message += "\n" + line.dropFirst(Self.continuation.count)
            } else if let entry = Self.parse(line, id: result.count) {
                result.append(entry)
            }
        }
        return result
    }

    /// The stored log as it is on disk, oldest first.
    public func rawText() -> String {
        lock.lock()
        defer { lock.unlock() }
        return [previous, current]
            .compactMap { try? Data(contentsOf: $0) }
            .map { String(decoding: $0, as: UTF8.self) }
            .joined()
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.removeItem(at: current)
    }

    // MARK: - private (call with the lock held)

    private func append(_ data: Data) {
        let manager = FileManager.default
        let size = ((try? manager.attributesOfItem(atPath: current.path))?[.size] as? NSNumber)?.intValue ?? 0
        if size > 0, size + data.count > maxFileBytes {
            try? manager.removeItem(at: previous)
            try? manager.moveItem(at: current, to: previous)
        }
        if !manager.fileExists(atPath: current.path) {
            manager.createFile(atPath: current.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: current) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    private static func parse(_ line: Substring, id: Int) -> LogEntry? {
        guard line.count > timeLength else { return nil }
        var rest = line.dropFirst(timeLength)
        func tag() -> String? {
            guard rest.hasPrefix(" ["), let close = rest.firstIndex(of: "]") else { return nil }
            let value = String(rest[rest.index(rest.startIndex, offsetBy: 2)..<close])
            rest = rest[rest.index(after: close)...]
            return value
        }
        guard let levelName = tag(), let level = LogLevel(rawValue: levelName),
              let categoryName = tag(), let category = LogCategory(rawValue: categoryName) else { return nil }
        if rest.hasPrefix(" ") { rest = rest.dropFirst() }
        return LogEntry(id: id, time: String(line.prefix(timeLength)), level: level, category: category, message: String(rest))
    }
}

/// The app-wide log.
public enum AppLog {
    public static let store: LogStore = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return LogStore(directory: base.appendingPathComponent("Logs", isDirectory: true))
    }()
}
