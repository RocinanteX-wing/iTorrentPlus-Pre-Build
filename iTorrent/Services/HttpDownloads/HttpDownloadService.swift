//
//  HttpDownloadService.swift
//  iTorrent+
//
//  Owns the HTTP/HTTPS download engine (HttpDownloadCore) for the whole app.
//

import Combine
import Foundation
import HttpDownloadCore
import OSLog

/// App-level owner of the HTTP download engine.
///
/// The engine is created and started at launch and follows iTorrent's own settings (cellular access). Transfers run
/// inside the app, so they continue exactly while the app runs, like torrents. Step 2 added what the list rows and the add-links
/// flow need (commands, link check, list entries). Nothing here touches the torrent engine. If the engine
/// cannot be set up, `isAvailable` is false and the rest of the app behaves exactly as before.
///
/// Safe to use from any thread: the engine is an actor, the record publisher is a thread-safe subject, and the
/// one piece of mutable state (`cancellables`) is only touched by the first `start()` call.
final class HttpDownloadService: @unchecked Sendable {
    static let shared = HttpDownloadService()

    /// Snapshots of the HTTP queue, delivered on the main thread. A new subscriber gets the current value at once.
    var records: AnyPublisher<[HttpDownloadRecord], Never> { recordsSubject.eraseToAnyPublisher() }
    var currentRecords: [HttpDownloadRecord] { recordsSubject.value }

    func record(for id: UUID) -> HttpDownloadRecord? {
        currentRecords.first { $0.id == id }
    }

    /// True while the engine is working on at least one download (used to keep the app alive in the background).
    var hasActiveDownloads: Bool {
        currentRecords.contains { $0.status.httpLiveActivityPhase != nil }
    }

    /// The App Group usable at run time, or nil. Diagnostic only in this step (see `AppGroupDiagnostics`).
    let appGroup: AppGroupResolution?

    /// The folder finished downloads are saved in (visible in the Files app), or nil if the engine is unavailable.
    let downloadsDirectory: URL?

    /// False if the engine could not be set up (for example, the storage folders cannot be created).
    var isAvailable: Bool { manager != nil }

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "iTorrent+", category: "HttpDownloads")
    private let recordsSubject = CurrentValueSubject<[HttpDownloadRecord], Never>([])
    private let manager: HttpDownloadManager?
    private let transport: InAppTransport?          // also used to check a link before it is added
    private var cancellables = Set<AnyCancellable>()
    private let lock = NSLock()
    private var started = false

    private init() {
        appGroup = AppGroupDiagnostics.resolve()
        do {
            let environment = try HttpDownloadEnvironment.standard()
            let persistence = environment.makePersistence()
            let transport = InAppTransport()        // transfers run inside the app, like torrents
            self.transport = transport
            self.manager = HttpDownloadManager(
                persistence: persistence,
                transport: transport,
                downloadsDirectory: environment.downloadsDirectory,
                settings: Self.settings(from: PreferencesStorage.shared)
            )
            self.downloadsDirectory = environment.downloadsDirectory
        } catch {
            self.manager = nil
            self.transport = nil
            self.downloadsDirectory = nil
            logger.error("HTTP downloads are unavailable: \(error.localizedDescription, privacy: .public)")
            Log.http.error("HTTP downloads are unavailable: \(error.localizedDescription)")
        }
    }

    /// Idempotent. Call early at launch: it loads the queue and continues what was being downloaded.
    func start() {
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard !alreadyStarted, let manager else { return }

        Self.discardOldBackgroundSession()
        observeSettings(manager)

        // `self` is Sendable (see the class comment), which also avoids capturing the non-Sendable subject.
        // Snapshots are delivered on the main thread so that list code can use them directly.
        Task { [self] in
            await manager.start()
            let initial = await manager.snapshot()
            await MainActor.run { recordsSubject.send(initial) }
            for await snapshot in manager.updates {
                await MainActor.run { recordsSubject.send(snapshot) }
            }
        }

        if let appGroup {
            logger.info("HTTP download engine started; App Group \(appGroup.identifier, privacy: .public) via \(appGroup.source.rawValue, privacy: .public)")
        } else {
            logger.info("HTTP download engine started; no App Group available (extensions cannot share data)")
        }
    }

    /// Once, after updating from a version that used a background session: end that session. Never on the main thread,
    /// where creating it once made iOS stop the app for taking too long to open.
    private static func discardOldBackgroundSession() {
        let done = "httpOldBackgroundSessionDiscarded"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        let identifier = "\(Bundle.main.bundleIdentifier ?? "iTorrentPlus").http-downloads"
        DispatchQueue.global(qos: .utility).async {
            InAppTransport.discardBackgroundSession(identifier: identifier)
            UserDefaults.standard.set(true, forKey: done)
        }
    }

    // MARK: - List support (Phase 4, step 2)

    /// What decides where each download appears in the list. Progress is left out on purpose, so the list is not
    /// rebuilt at the engine's progress rate. Delivered on the main thread, current value first.
    var listEntries: AnyPublisher<[HttpListEntry], Never> {
        recordsSubject
            .map { records in records.map { HttpListEntry($0) } }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    // MARK: - Commands (used by the list rows and the add-links flow)

    /// Queues a download. Throws `HttpDownloadError` (duplicate, plain HTTP turned off, unsupported URL) or
    /// `LinkIntakeError.engineUnavailable`.
    @discardableResult
    func add(url: URL) async throws -> UUID {
        let manager = try requireManager()
        start()
        return try await manager.add(url: url)
    }

    func pause(_ id: UUID) async throws { try await requireManager().pause(id) }
    func resume(_ id: UUID) async throws { try await requireManager().resume(id) }
    func remove(_ id: UUID, deleteFiles: Bool) async throws { try await requireManager().remove(id, deleteFiles: deleteFiles) }
    func retry(_ id: UUID) async throws { try await requireManager().retry(id) }
    func setConnections(_ count: Int, for id: UUID) async throws { try await requireManager().setConnections(id, to: count) }
    func setPriorities(_ value: DownloadPriorities, for id: UUID) async throws { try await requireManager().setPriorities(id, value) }

    /// Speed and time left, as the engine measures them.
    func statistics(for id: UUID) async -> DownloadStatistics? {
        guard let manager else { return nil }
        return await manager.statistics(for: id)
    }

    /// Asks the server what a link is without downloading it (the same two header-only requests the engine makes
    /// before a download). Nothing is sent for plain http:// links while plain HTTP is turned off.
    func probeOutcome(for url: URL) async -> LinkProbeOutcome {
        guard let transport else { return .unknown }
        let preferences = PreferencesStorage.shared
        if url.scheme?.lowercased() == "http", !preferences.httpAllowPlainHTTP { return .unknown }
        let responses = await transport.probe(url: url, headers: [:], allowsCellular: preferences.isCellularEnabled)
        guard let result = try? ProbeInterpreter.interpret(head: responses.head, rangeProbe: responses.rangeProbe, requestedURL: url)
        else { return .unknown }
        return LinkClassifier.outcome(of: result)
    }

    private func requireManager() throws -> HttpDownloadManager {
        guard let manager else { throw LinkIntakeError.engineUnavailable }
        return manager
    }

    // MARK: - Settings

    private static func settings(from preferences: PreferencesStorage) -> HttpDownloadSettings {
        HttpDownloadSettings(
            defaultConnections: preferences.httpDefaultConnections,
            maxSimultaneousDownloads: preferences.httpMaxSimultaneousDownloads,
            allowInsecureHTTP: preferences.httpAllowPlainHTTP,
            allowsCellular: preferences.isCellularEnabled
        )
    }

    /// Keeps the engine in line with the app's settings. A change applies to requests started afterwards;
    /// transfers already running keep the network policy they were started with.
    private func observeSettings(_ manager: HttpDownloadManager) {
        let preferences = PreferencesStorage.shared
        Publishers.CombineLatest4(
            preferences.$httpDefaultConnections,
            preferences.$httpMaxSimultaneousDownloads,
            preferences.$httpAllowPlainHTTP,
            preferences.$isCellularEnabled
        )
        .dropFirst()
        .sink { connections, simultaneous, plainHTTP, cellular in
            let settings = HttpDownloadSettings(
                defaultConnections: connections,
                maxSimultaneousDownloads: simultaneous,
                allowInsecureHTTP: plainHTTP,
                allowsCellular: cellular
            )
            Task { await manager.updateSettings(settings) }
        }
        .store(in: &cancellables)
    }
}
