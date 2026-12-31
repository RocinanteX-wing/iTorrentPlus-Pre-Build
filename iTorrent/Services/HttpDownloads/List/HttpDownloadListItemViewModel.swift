//
//  HttpDownloadListItemViewModel.swift
//  iTorrent+
//
//  One row of the main list for an HTTP/HTTPS download. It follows the torrent row (TorrentListItemViewModel):
//  it identifies itself by its download, updates itself while the engine reports progress, and never makes the
//  list rebuild at the progress rate. A tap opens the details screen (HttpDownloadDetailsViewModel).
//
//  Its state is only touched on the main thread (UI callbacks and a main-thread subscription), which is why the
//  class can be marked Sendable.
//

import Combine
import HttpDownloadCore
import MvvmFoundation
import SwiftUI
import UIKit

class HttpDownloadListItemViewModel: BaseViewModelWith<HttpListEntry>, MvvmSelectableProtocol, ObservableObject, Identifiable, @unchecked Sendable {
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
        record = HttpDownloadService.shared.record(for: model.id)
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
            self?.showDetails()
        }
    }

    override func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

// MARK: - Actions
extension HttpDownloadListItemViewModel {
    func showDetails() {
        navigate(to: HttpDownloadDetailsViewModel.self, with: downloadID, by: .detail(asRoot: true))
    }

    /// Swipe and menu entry.
    func confirmRemove() {
        guard let record else { return }
        confirmHttpRemoval(of: record) { [weak self] deleteFile in
            self?.remove(deleteFile: deleteFile)
        }
    }

    func contextMenuConfiguration() -> UIContextMenuConfiguration {
        let id = downloadID
        // The same pop-up of the details screen as a torrent row; tapping it opens the screen.
        return UIContextMenuConfiguration(identifier: nil, previewProvider: {
            HttpDownloadDetailsViewModel.resolveVC(with: id)
        }) { [weak self] _ in
            guard let self, let record = self.record else { return nil }
            let pause = UIAction(title: %"details.pause", image: .init(systemName: "pause.fill"), attributes: record.status.httpCanPause ? [] : .hidden, handler: { [weak self] _ in
                self?.pause()
            })
            let resume = UIAction(title: %"details.start", image: .init(systemName: "play.fill"), attributes: record.status.httpCanResume ? [] : .hidden, handler: { [weak self] _ in
                self?.resume()
            })
            let retry = UIAction(title: "Retry", image: .init(systemName: "arrow.clockwise"), attributes: record.status.httpCanRetry ? [] : .hidden, handler: { [weak self] _ in
                self?.retry()
            })
            let delete = UIAction(title: %"common.delete", image: UIImage(systemName: "trash.fill"), attributes: .destructive) { [weak self] _ in
                self?.confirmRemove()
            }
            return UIMenu(title: record.filename, children: [
                pause,
                resume,
                retry,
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

    func retry() {
        run { try await HttpDownloadService.shared.retry($0) }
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
        alert(title: %"common.error", message: HttpDownloadErrorText.message(for: error), actions: [.init(title: %"common.close", style: .cancel)])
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

        if let percent = record.percentText {
            progressText = %"\(record.downloadedText) of \(record.sizeText) (\(percent))"
        } else {
            progressText = record.status == .completed ? record.downloadedText : "\(record.downloadedText) (size unknown)"
        }

        switch record.status {
        case .downloading:
            var text = record.stateName
            if let statistics {
                text += " - ↓ \(statistics.speedText) - \(statistics.etaText)"
            }
            statusText = text
        case .failed, .needsAttention:
            statusText = "\(record.stateName) - \(record.problemDescription ?? "")"
        default:
            statusText = record.stateName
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
