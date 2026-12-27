import Foundation

/// What the app was doing when it was last seen. Kept in a small file and refreshed while the app runs.
public struct SessionState: Codable, Equatable, Sendable {
    public var startedAt: Date
    public var lastSeenAt: Date
    public var version: String
    public var inForeground: Bool
    /// The background keep-alive (silent audio or location) was on.
    public var keptAlive: Bool
    public var memoryBytes: Int64?
    public var peakMemoryBytes: Int64?
    public var memoryWarnings: Int
    public var endedNormally: Bool
}

public enum PreviousSession: Equatable, Sendable {
    case none
    case endedNormally
    /// In the background without keep-alive: iOS ends suspended apps all the time.
    case endedWhileSuspended(SessionState)
    /// In the background although the keep-alive was on.
    case endedInBackground(SessionState)
    case endedWhileOpen(SessionState)
}

/// Notices that the previous run did not end normally. This is how a kill by iOS is seen from inside the app, which gets
/// no chance to say anything at the moment it happens.
public final class SessionJournal: @unchecked Sendable {
    private let fileURL: URL
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var state: SessionState?

    public init(fileURL: URL, now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.now = now
    }

    /// Reads how the previous run ended and starts recording this one. Call once per launch.
    public func begin(version: String, inForeground: Bool) -> PreviousSession {
        lock.lock()
        defer { lock.unlock() }
        let previous = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(SessionState.self, from: $0) }
        let date = now()
        state = SessionState(startedAt: date, lastSeenAt: date, version: version, inForeground: inForeground,
                             keptAlive: false, memoryBytes: nil, peakMemoryBytes: nil, memoryWarnings: 0, endedNormally: false)
        save()
        guard let previous else { return .none }
        if previous.endedNormally { return .endedNormally }
        if previous.inForeground { return .endedWhileOpen(previous) }
        return previous.keptAlive ? .endedInBackground(previous) : .endedWhileSuspended(previous)
    }

    public func update(_ change: (inout SessionState) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard var value = state else { return }
        change(&value)
        value.lastSeenAt = now()
        state = value
        save()
    }

    public func recordMemory(_ bytes: Int64) {
        update {
            $0.memoryBytes = bytes
            $0.peakMemoryBytes = max($0.peakMemoryBytes ?? 0, bytes)
        }
    }

    /// The log line for a previous session, or nil when there is nothing to say.
    public static func report(_ previous: PreviousSession) -> (level: LogLevel, message: String)? {
        let level: LogLevel
        let what: String
        let state: SessionState
        switch previous {
        case .none, .endedNormally:
            return nil
        case .endedWhileSuspended(let s):
            (level, what, state) = (.info, "Previous session was ended while suspended in the background (normal for iOS)", s)
        case .endedInBackground(let s):
            (level, what, state) = (.warning, "Previous session ended unexpectedly in the background while kept alive", s)
        case .endedWhileOpen(let s):
            (level, what, state) = (.error, "Previous session ended unexpectedly while the app was open", s)
        }
        var details = ["version \(state.version)", "lasted \(Int(state.lastSeenAt.timeIntervalSince(state.startedAt))) s or more"]
        if let memory = state.memoryBytes { details.append("memory \(SystemProbe.megabytes(memory))") }
        if let peak = state.peakMemoryBytes { details.append("peak \(SystemProbe.megabytes(peak))") }
        if state.memoryWarnings > 0 { details.append("\(state.memoryWarnings) memory warnings") }
        var message = "\(what): \(details.joined(separator: ", "))."
        if level != .info { message += " A crash, iOS reclaiming memory, a restart of the phone or an app update all look like this." }
        return (level, message)
    }

    private func save() {
        guard let state, let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
