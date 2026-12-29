//
//  AppDiagnostics.swift
//  iTorrent+
//
//  What the log needs from the app's life cycle: device and version, how the previous run ended, memory use, foreground
//  and background, uncaught exceptions, the system's crash reports, and HTTP download events.
//

import Combine
import Foundation
import HttpDownloadCore
import os
import UIKit
#if os(iOS)
import MetricKit
#endif

/// Mutable state is only touched on the main thread; the journal and the log store guard themselves.
final class AppDiagnostics: @unchecked Sendable {
    static let shared = AppDiagnostics()

    private let journal = SessionJournal(
        fileURL: URL.applicationSupportDirectory.appendingPathComponent("Logs/session.json")
    )
    private var memorySteps = MemoryStepDetector()
    private var planner = HttpLogPlanner()
    private var cancellables = Set<AnyCancellable>()
    private var summary = "iTorrent+"
    private var keptAlive = false

    /// Call first thing at launch.
    @MainActor
    func start(_ application: UIApplication) {
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        summary = "iTorrent+ \(version), \(SystemProbe.modelIdentifier), iOS \(UIDevice.current.systemVersion)"

        // Not yet active at this point; `didBecomeActive` below marks the run as in the foreground.
        let previous = journal.begin(version: version, inForeground: application.applicationState == .active)
        let free = (try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        Log.app.info("Launched: \(summary), free storage \(free.map(SystemProbe.megabytes) ?? "unknown")")
        if let report = SessionJournal.report(previous) {
            AppLog.store.write(report.level, .app, report.message)
        }

        NSSetUncaughtExceptionHandler { exception in
            Log.app.error("Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "no reason")\n"
                + exception.callStackSymbols.prefix(40).joined(separator: "\n"))
        }

        observeLifeCycle()
        sampleMemory()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.sampleMemory() }
        RunLoop.main.add(timer, forMode: .common)

        HttpDownloadService.shared.records
            .sink { [weak self] records in self?.logHTTP(records) }
            .store(in: &cancellables)

#if os(iOS)
        if #available(iOS 27.0, *) {
            Task.detached { await Self.readSystemReports() }
        }
#endif
    }

    /// The background keep-alive was switched on or off.
    func keepAlive(_ on: Bool) {
        guard on != keptAlive else { return }
        keptAlive = on
        journal.update { $0.keptAlive = on }
        Log.app.info(on ? "Background keep-alive started" : "Background keep-alive stopped")
    }

    /// The whole log, with a line about the app and the device on top.
    func exportText() -> String {
        "\(summary)\nExported \(Date().formatted(date: .abbreviated, time: .standard))\n\n\(AppLog.store.rawText())"
    }

    // MARK: - private

    private func observeLifeCycle() {
        observe(UIApplication.didBecomeActiveNotification) { diagnostics in
            diagnostics.journal.update { $0.inForeground = true }
        }
        observe(UIApplication.willEnterForegroundNotification) { diagnostics in
            diagnostics.journal.update { $0.inForeground = true }
            Log.app.info("Back to the foreground")
        }
        observe(UIApplication.didEnterBackgroundNotification) { diagnostics in
            diagnostics.sampleMemory()
            diagnostics.journal.update { $0.inForeground = false }
            Log.app.info("Entered the background")
        }
        observe(UIApplication.willTerminateNotification) { diagnostics in
            Log.app.info("Closing")
            diagnostics.journal.update { $0.endedNormally = true }
        }
        observe(UIApplication.didReceiveMemoryWarningNotification) { diagnostics in
            diagnostics.journal.update { $0.memoryWarnings += 1 }
            Log.app.warning("Memory warning from iOS\(diagnostics.memoryText())")
        }
    }

    private func observe(_ name: Notification.Name, _ action: @escaping (AppDiagnostics) -> Void) {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            action(self)
        }
    }

    private func sampleMemory() {
        guard let bytes = SystemProbe.memoryFootprint() else { return }
        journal.recordMemory(bytes)
        if memorySteps.shouldReport(bytes) { Log.app.debug("Memory\(memoryText())") }
    }

    private func memoryText() -> String {
        guard let bytes = SystemProbe.memoryFootprint() else { return "" }
        let available = Int64(os_proc_available_memory())
        return " (app memory \(SystemProbe.megabytes(bytes)), \(SystemProbe.megabytes(available)) still available)"
    }

    private func logHTTP(_ records: [HttpDownloadRecord]) {
        for event in planner.events(for: records) {
            AppLog.store.write(event.level, .http, event.wantsMemory ? event.message + memoryText() : event.message)
        }
    }

#if os(iOS)
    /// Crash, hang and memory-limit reports that iOS collects and hands over, usually at a later launch.
    @available(iOS 27.0, *)
    private static func readSystemReports() async {
        let manager = MetricManager()
        for await report in manager.diagnosticReports {
            if case .diskWriteException = report.result {
                // Not a failure: iOS notes every app that writes over 1 GB in a day, which large downloads do.
                Log.app.info("iOS noted heavy disk writing (over 1 GB in a day). Expected with large downloads; nothing was stopped.")
                continue
            }
            let kind: String
            switch report.result {
            case .crash: kind = "crash"
            case .hang: kind = "hang"
            case .memoryException: kind = "ended for using too much memory"
            default: kind = "diagnostic"
            }
            let json = (try? JSONEncoder().encode(report))
                .map { String(decoding: $0.prefix(20_000), as: UTF8.self) } ?? "(could not be encoded)"
            Log.app.error("Report from iOS: \(kind), \(report.timeRange.start.formatted())\n\(json)")
        }
    }
#endif
}
