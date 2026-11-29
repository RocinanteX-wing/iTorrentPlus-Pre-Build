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
/// Step 1 of Phase 4: the engine is created and started at launch, attached to a background `URLSession`,
/// and follows iTorrent's own settings (cellular access). There is no user interface for it yet, and
/// nothing here touches the torrent engine. If the engine cannot be set up, `isAvailable` is false and
/// the rest of the app behaves exactly as before.
final class HttpDownloadService {
    static let shared = HttpDownloadService()

    /// Stable for the lifetime of an installation: iOS uses it to hand finished transfers back after a relaunch.
    static var sessionIdentifier: String { "\(Bundle.main.bundleIdentifier ?? "iTorrentPlus").http-downloads" }

    /// Snapshots of the HTTP queue. Delivered on an arbitrary thread: UI code must `receive(on: DispatchQueue.main)`.
    var records: AnyPublisher<[HttpDownloadRecord], Never> { recordsSubject.eraseToAnyPublisher() }
    var currentRecords: [HttpDownloadRecord] { recordsSubject.value }

    /// The App Group usable at run time, or nil. Diagnostic only in this step (see `AppGroupDiagnostics`).
    let appGroup: AppGroupResolution?

    /// False if the engine could not be set up (for example, the storage folders cannot be created).
    var isAvailable: Bool { manager != nil }

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "iTorrent+", category: "HttpDownloads")
    private let recordsSubject = CurrentValueSubject<[HttpDownloadRecord], Never>([])
    private let manager: HttpDownloadManager?
    private let transport: BackgroundURLSessionTransport?
    private var cancellables = Set<AnyCancellable>()
    private let lock = NSLock()
    private var started = false

    private init() {
        appGroup = AppGroupDiagnostics.resolve()
        do {
            let environment = try HttpDownloadEnvironment.standard()
            let persistence = environment.makePersistence()
            let transport = BackgroundURLSessionTransport(
                sessionIdentifier: Self.sessionIdentifier,
                partURL: { persistence.partURL(for: $0, chunk: $1) }
            )
            self.transport = transport
            self.manager = HttpDownloadManager(
                persistence: persistence,
                transport: transport,
                downloadsDirectory: environment.downloadsDirectory,
                settings: Self.settings(from: PreferencesStorage.shared)
            )
        } catch {
            self.transport = nil
            self.manager = nil
            logger.error("HTTP downloads are unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Idempotent. Call as early as possible at launch so iOS can deliver transfers that finished while the app was not running.
    func start() {
        lock.lock()
        let alreadyStarted = started
        started = true
        lock.unlock()
        guard !alreadyStarted, let manager, let transport else { return }

        transport.activate()
        observeSettings(manager)

        let subject = recordsSubject
        Task {
            await manager.start()
            subject.send(await manager.snapshot())
            for await snapshot in manager.updates {
                subject.send(snapshot)
            }
        }

        if let appGroup {
            logger.info("HTTP download engine started; App Group \(appGroup.identifier, privacy: .public) via \(appGroup.source.rawValue, privacy: .public)")
        } else {
            logger.info("HTTP download engine started; no App Group available (extensions cannot share data)")
        }
    }

    /// Forward from `application(_:handleEventsForBackgroundURLSession:completionHandler:)`.
    func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.sessionIdentifier, let transport else {
            completionHandler()
            return
        }
        start()
        transport.setBackgroundEventsCompletionHandler { completionHandler() }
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
