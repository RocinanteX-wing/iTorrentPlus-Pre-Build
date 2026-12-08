//
//  UIViewController+AddLinks.swift
//  iTorrent+
//
//  The "add links" flow shared by the list's Add menu and by links that arrive from outside the app.
//

import HttpDownloadCore
import UIKit

extension UIViewController {
    /// Result of an add-links action: the summary, if there is anything to tell. Success needs no alert; the new rows appear.
    func presentLinkSummary(_ message: String) {
        let alert = UIAlertController(title: "Add Links", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: %"common.close", style: .cancel))
        present(alert, animated: true)
    }

    /// For an `http(s)` link that arrives from outside the app (see `SceneDelegate.tryOpenRemoteAddTorrent`).
    /// Returns true if the link was handled here as a download (or reported as unusable); false if it is a torrent
    /// file and the caller should continue with the torrent flow.
    @MainActor
    func addHttpDownloadUnlessTorrent(_ url: URL) async -> Bool {
        let report = await LinkIntake.process(
            text: url.absoluteString,
            probe: { await HttpDownloadService.shared.probeOutcome(for: $0) },
            add: { try await HttpDownloadService.shared.add(url: $0) })
        guard report.torrentURLs.isEmpty, !report.wasCancelled else { return false }
        if let message = report.summaryMessage() { presentLinkSummary(message) }
        return true
    }
}
