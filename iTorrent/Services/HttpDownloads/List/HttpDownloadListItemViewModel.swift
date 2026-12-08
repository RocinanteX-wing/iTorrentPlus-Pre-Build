//
//  HttpDownloadListItemViewModel.swift
//  iTorrent+
//
//  One row of the main list for an HTTP/HTTPS download. It follows the torrent row (TorrentListItemViewModel):
//  it identifies itself by its download, updates itself while the engine reports progress, and never makes the
//  list rebuild at the progress rate.
//

import Combine
import HttpDownloadCore
import LibTorrent
import MvvmFoundation
import SwiftUI
import UIKit

class HttpDownloadListItemViewModel: BaseViewModelWith<HttpListEntry>, MvvmSelectableProtocol, ObservableObject, Identifiable {
    enum Problem {
        case none
        case attention
        case failed
    }

    var selectAction: (() -> Void)?
    private(set) var downloadID = UUID()
    var id: UUID { downloadID }

    @Published var title: String = ""
    @Published var progressText: String = ""
    @Published var statusText: String = ""
    @Published var progress: Double = 0
    @Published var isInsecure: Bool = false
    @Published var problem: Problem = .none

    private var record: HttpDownloadRecord?
    private var statistics: DownloadStatistics?
    private var isRefreshingStatistics = false

    override func prepare(with model: HttpListEntry) {
        downloadID = model.id
        title = model.filename
        isInsecure = model.isInsecure
        record = HttpDownloadService.shared.currentRecords.first { $0.id == model.id }
        updateUI()

        let id = model.id
        disposeBag.bind {
            HttpDownloadService.shared.records
                .compactMap { records in records.first { $0.id == id } }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] record in
                    self?.record = record
                    self?.updateUI()
                    self?.refreshStatistics()
                }
        }

        selectAction = { [weak self] in
            self?.showActions()
        }
    }

    override func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

// MARK: - Actions
extension HttpDownloadListItemViewModel {
    /// Tap on the row: what can be done with this download, as a small sheet. (A details screen comes with a later step.)
    func showActions() {
        guard let record else { return }
        var actions: [MvvmAlertAction] = []
        if record.status.httpCanPause {
            actions.append(.init(title: %"details.pause", style: .default, action: { [weak self] in self?.pause() }))
        }
        if record.status.httpCanResume {
            actions.append(.init(title: %"details.start", style: .default, action: { [weak self] in self?.resume() }))
        }
        actions.append(.init(title: %"common.delete", style: .destructive, action: { [weak self] in self?.confirmRemove() }))
        actions.append(.init(title: %"common.cancel", style: .cancel, isPrimary: true))
        alert(title: record.filename, message: detailsMessage(for: record), style: .actionSheet, actions: actions)
    }

    /// Swipe and menu entry. Finished downloads can keep their file; unfinished ones only have partial data.
    func confirmRemove() {
        guard let record else { return }
        var actions: [MvvmAlertAction] = []
        if record.status == .completed || record.status == .assembling {
            actions.append(.init(title: "Remove and Delete File", style: .destructive, action: { [weak self] in self?.remove(deleteFile: true) }))
            actions.append(.init(title: "Remove, Keep File", style: .default, action: { [weak self] in self?.remove(deleteFile: false) }))
        } else {
            actions.append(.init(title: %"common.delete", style: .destructive, action: { [weak self] in self?.remove(deleteFile: true) }))
        }
        actions.append(.init(title: %"common.cancel", style: .cancel, isPrimary: true))
        alert(title: "Remove download?", message: record.filename, actions: actions)
    }

    func contextMenuConfiguration() -> UIContextMenuConfiguration {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self, let record = self.record else { return nil }
            let pause = UIAction(title: %"details.pause", image: .init(systemName: "pause.fill"), attributes: record.status.httpCanPause ? [] : .hidden, handler: { [weak self] _ in
                self?.pause()
            })
            let resume = UIAction(title: %"details.start", image: .init(systemName: "play.fill"), attributes: record.status.httpCanResume ? [] : .hidden, handler: { [weak self] _ in
                self?.resume()
            })
            let delete = UIAction(title: %"common.delete", image: UIImage(systemName: "trash.fill"), attributes: .destructive) { [weak self] _ in
                self?.confirmRemove()
            }
            return UIMenu(title: record.filename, children: [
                pause,
                resume,
                UIMenu(options: .displayInline, children: [delete])
            ])
        }
    }

    func pause() {
        run { try await HttpDownloadService.shared.pause($0) }
    }

    func resume() {
        run { try await HttpDownloadService.shared.resume($0) }
    }

    private func remove(deleteFile: Bool) {
        run { try await HttpDownloadService.shared.remove($0, deleteFiles: deleteFile) }
    }

    private func run(_ command: @escaping @Sendable (UUID) async throws -> Void) {
        let id = downloadID
        Task { [weak self] in
            do {
                try await command(id)
            } catch {
                await self?.presentError(error)
            }
        }
    }

    @MainActor
    private func presentError(_ error: Error) {
        let message: String
        switch error {
        case HttpDownloadError.invalidState(let reason):
            message = String(reason.prefix(1)).uppercased() + String(reason.dropFirst()) + "."
        case HttpDownloadError.unknownDownload:
            message = "This download no longer exists."
        case LinkIntakeError.engineUnavailable:
            message = "HTTP downloads are not available on this device."
        default:
            message = "The action could not be completed."
        }
        alert(title: %"common.error", message: message, actions: [.init(title: %"common.close", style: .cancel)])
    }

    private func detailsMessage(for record: HttpDownloadRecord) -> String {
        var lines = [URLRedaction.host(record.originalURL), statusText, progressText]
        if record.isInsecure { lines.append("Not encrypted (plain HTTP)") }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

// MARK: - Presentation
private extension HttpDownloadListItemViewModel {
    func updateUI() {
        guard let record else {
            statusText = ""
            return
        }

        title = record.filename
        isInsecure = record.isInsecure
        progress = record.fractionCompleted ?? 0

        let done = UInt64(max(0, record.downloadedBytes)).bitrateToHumanReadable
        if let total = record.totalBytes, total > 0 {
            let percent = "\(String(format: "%.2f", progress * 100))%"
            let totalText = UInt64(total).bitrateToHumanReadable
            progressText = %"\(done) of \(totalText) (\(percent))"
        } else {
            progressText = record.status == .completed ? done : "\(done) (size unknown)"
        }

        switch record.status {
        case .queued:
            statusText = "Queued"
        case .probing:
            statusText = "Checking link..."
        case .downloading:
            var text = TorrentHandle.State.downloading.name
            if let statistics {
                text += " - ↓ \(statistics.currentSpeed.wholeNumber.bitrateToHumanReadable)/s"
                // Longer than 100 days is not a useful estimate (and keeps the formatter in a sane range).
                text += " - \(statistics.eta.flatMap { $0.isFinite && $0 < 8_640_000 ? $0.wholeNumber.timeString : nil } ?? %"time.infinity")"
            }
            statusText = text
        case .retrying:
            statusText = "Retrying..."
        case .assembling:
            statusText = "Saving file..."
        case .paused:
            statusText = TorrentHandle.State.paused.name
        case .completed:
            statusText = TorrentHandle.State.finished.name
        case .failed:
            statusText = "Failed - \(record.problemDescription ?? "")"
        case .needsAttention:
            statusText = "Needs attention - \(record.problemDescription ?? "")"
        }

        switch record.status {
        case .failed: problem = .failed
        case .needsAttention: problem = .attention
        default: problem = .none
        }
    }

    /// Speed and time left come from the engine (it already averages them and knows about pauses).
    func refreshStatistics() {
        guard record?.status == .downloading else {
            if statistics != nil { statistics = nil; updateUI() }
            return
        }
        guard !isRefreshingStatistics else { return }
        isRefreshingStatistics = true
        let id = downloadID
        Task { [weak self] in
            let statistics = await HttpDownloadService.shared.statistics(for: id)
            await self?.applyStatistics(statistics)
        }
    }

    @MainActor
    func applyStatistics(_ statistics: DownloadStatistics?) {
        isRefreshingStatistics = false
        self.statistics = statistics
        updateUI()
    }
}

private extension Double {
    /// Rounded, never negative, and safe for NaN and infinity (a plain `UInt64(_:)` would crash on them).
    var wholeNumber: UInt64 {
        guard isFinite, self > 0 else { return 0 }
        return self >= Double(UInt64.max) ? UInt64.max : UInt64(self.rounded())
    }
}
