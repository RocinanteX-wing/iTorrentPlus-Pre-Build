//
//  TorrentListViewModel+HttpActions.swift
//  iTorrent+
//
//  Edit mode of the main list: play, pause, retry (the arrow button) and delete also work on selected HTTP downloads.
//  The torrent actions keep their own code; each one only calls the matching function here first.
//

import Foundation
import HttpDownloadCore
import MvvmFoundation

extension TorrentListViewModel {
    private func httpModels(at indexPaths: [IndexPath]) -> [HttpDownloadListItemViewModel] {
        indexPaths.compactMap { sections[$0.section].items[$0.item] as? HttpDownloadListItemViewModel }
    }

    /// The statuses of the selected HTTP downloads (the toolbar buttons are enabled from these).
    func httpStatuses(at indexPaths: [IndexPath]) -> [UnifiedStatus] {
        httpModels(at: indexPaths).compactMap { HttpDownloadService.shared.record(for: $0.downloadID)?.status }
    }

    func resumeSelectedHttpDownloads(at indexPaths: [IndexPath]) {
        for model in httpModels(at: indexPaths) where HttpDownloadService.shared.record(for: model.downloadID)?.status.httpCanResume == true {
            model.resume()
        }
    }

    func pauseSelectedHttpDownloads(at indexPaths: [IndexPath]) {
        for model in httpModels(at: indexPaths) where HttpDownloadService.shared.record(for: model.downloadID)?.status.httpCanPause == true {
            model.pause()
        }
    }

    func retrySelectedHttpDownloads(at indexPaths: [IndexPath]) {
        for model in httpModels(at: indexPaths) where HttpDownloadService.shared.record(for: model.downloadID)?.status.httpCanRetry == true {
            model.retry()
        }
    }

    /// Removes the selected items when at least one of them is an HTTP download, and returns true. With only torrents selected it
    /// does nothing and returns false, so `deleteAllSelected` runs its original code.
    func deleteSelectedHttpDownloads(at indexPaths: [IndexPath]) -> Bool {
        let selectedHttp = httpModels(at: indexPaths)
        guard !selectedHttp.isEmpty else { return false }

        let torrentModels = indexPaths.compactMap { sections[$0.section].items[$0.item] as? TorrentListItemViewModel }
        var names = torrentModels.map { $0.torrentHandle.snapshot.name }
        names += selectedHttp.compactMap { HttpDownloadService.shared.record(for: $0.downloadID)?.filename }
        let ids = selectedHttp.map(\.downloadID)

        func remove(deleteFiles: Bool) {
            for torrentModel in torrentModels {
                TorrentService.shared.removeTorrent(by: torrentModel.torrentHandle.snapshot.infoHashes, deleteFiles: deleteFiles)
            }
            for id in ids {
                Task { _ = try? await HttpDownloadService.shared.remove(id, deleteFiles: deleteFiles) }
            }
        }

        alert(title: "Remove selected items?", message: names.joined(separator: "\n\n"), actions: [
            .init(title: "Remove and Delete Files", style: .destructive, action: { remove(deleteFiles: true) }),
            .init(title: "Remove, Keep Files", style: .default, action: { remove(deleteFiles: false) }),
            .init(title: %"common.cancel", style: .cancel, isPrimary: true)
        ])
        return true
    }
}
