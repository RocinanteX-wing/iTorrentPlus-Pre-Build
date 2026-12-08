//
//  TorrentListViewController+Links.swift
//  iTorrent+
//
//  Add menu > URL. One or several links, torrent file links and download links alike.
//    - http(s) links to ordinary files become HTTP downloads (HttpDownloadService).
//    - A single link to a .torrent file (by name, or because the server says so) goes through the torrent flow
//      exactly as before: download the file, open the add-torrent screen.
//    - Several links at once: downloads are queued, torrent links are listed as not added (each needs its own
//      add-torrent screen).
//    - Magnet links still have their own menu entry, as before.
//

import HttpDownloadCore
import LibTorrent
import MvvmFoundation
import UIKit

extension TorrentListViewController {
    func presentAddLinks() {
        #if os(visionOS)
        viewModel.textInput(title: "Add Link", message: "Link to a file or a .torrent file", placeholder: "https://example.com/file.zip", cancel: %"common.cancel", accept: %"common.add") { [weak self] text in
            guard let text else { return }
            self?.addLinks(from: text)
        }
        #else
        viewModel.textMultilineInput(title: "Add Links", message: "One link per line. Several links become downloads; torrents are added one at a time.", placeholder: "https://example.com/file.zip", accept: %"common.add") { [weak self] text in
            guard let text else { return }
            self?.addLinks(from: text)
        }
        #endif
    }

    private func addLinks(from text: String) {
        let links = LinkClassifier.extractLinks(from: text)
        guard !links.isEmpty else {
            presentLinkSummary("No links found in the text.")
            return
        }

        let needsNetwork = links.contains { LinkClassifier.classify($0) == .httpURL }
        let progress: LinkCheckProgress? = needsNetwork ? LinkCheckProgress(host: self) : nil
        let task = Task { @MainActor [weak self] in
            let report = await LinkIntake.process(
                text: text,
                probe: { await HttpDownloadService.shared.probeOutcome(for: $0) },
                add: { try await HttpDownloadService.shared.add(url: $0) })
            guard !report.wasCancelled else { return }

            let finish: () -> Void = { [weak self] in
                self?.finishAddingLinks(report)
            }
            if let progress { progress.finish(finish) } else { finish() }
        }
        progress?.onCancel = { task.cancel() }
        progress?.start()
    }

    private func finishAddingLinks(_ report: LinkIntakeReport) {
        var skippedTorrentLinks = report.torrentLinkCount
        // One link to a .torrent file keeps the old behaviour: fetch it and show the add-torrent screen.
        if report.totalLinks == 1, report.magnets.isEmpty, let url = report.torrentURLs.first {
            skippedTorrentLinks = 0
            addRemoteTorrent(from: url)
        }
        if let message = report.summaryMessage(skippedTorrentLinks: skippedTorrentLinks) {
            presentLinkSummary(message)
        }
    }

    private func addRemoteTorrent(from url: URL) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let torrentFile = try await TorrentFile.download(from: url)
                TorrentAddViewModel.present(with: torrentFile, from: self)
            } catch {
                presentRemoteTorrentDownloadError(error, url: url)
            }
        }
    }
}
