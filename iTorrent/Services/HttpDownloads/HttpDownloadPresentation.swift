//
//  HttpDownloadPresentation.swift
//  iTorrent+
//
//  Words and numbers for HTTP downloads, shared by the list row, the details screen and the Live Activity so that
//  they always agree. The rules behind them (what is safe to show, what counts as unknown) live in HttpDownloadCore.
//

import HttpDownloadCore
import LibTorrent
import MvvmFoundation
import UIKit

extension DownloadStatistics {
    /// "3.2 MB/s"
    var speedText: String { "\(displaySpeed.bitrateToHumanReadable)/s" }

    /// Time left as the torrent screens write it, or "∞" when there is no usable estimate.
    var etaText: String { displayETA.map { $0.timeString } ?? %"time.infinity" }

    var averageSpeedText: String { "\(Self.whole(averageSpeed).bitrateToHumanReadable)/s" }

    /// A dash when nothing was measured (a download finished by an earlier version has no record of it).
    var activeTimeText: String { activeSeconds >= 1 ? Self.whole(activeSeconds).timeString : "—" }
}

extension HttpDownloadRecord {
    /// The state's name. Words that torrents already have are taken from the torrent states, so both kinds read alike.
    var stateName: String {
        switch status {
        case .queued: return "Queued"
        case .probing: return "Checking link..."
        case .downloading: return TorrentHandle.State.downloading.name
        case .retrying: return "Retrying..."
        case .assembling: return "Saving file..."
        case .paused: return TorrentHandle.State.paused.name
        case .completed: return TorrentHandle.State.finished.name
        case .failed: return "Failed"
        case .needsAttention: return "Needs attention"
        }
    }

    var downloadedText: String { UInt64(max(0, downloadedBytes)).bitrateToHumanReadable }

    /// "Unknown" when the server did not say how big the file is.
    var sizeText: String {
        guard let totalBytes, totalBytes > 0 else { return "Unknown" }
        return UInt64(totalBytes).bitrateToHumanReadable
    }

    /// "57.64%", or nil while the size is unknown.
    var percentText: String? {
        fractionCompleted.map { "\(String(format: "%.2f", $0 * 100))%" }
    }

    /// The link without secrets (query strings and opaque path parts are masked). Safe to display and to log.
    var sourceText: String { URLRedaction.redacted(originalURL) }
}

// MARK: - Shared alerts

enum HttpDownloadErrorText {
    /// What to tell the person when a command (pause, resume, retry, remove, connections) fails.
    static func message(for error: Error) -> String {
        switch error {
        case HttpDownloadError.invalidState(let reason):
            return String(reason.prefix(1)).uppercased() + String(reason.dropFirst()) + "."
        case HttpDownloadError.unknownDownload:
            return "This download no longer exists."
        case LinkIntakeError.engineUnavailable:
            return "HTTP downloads are not available on this device."
        default:
            return "The action could not be completed."
        }
    }
}

extension MvvmViewModelProtocol {
    /// "Remove this download?" Finished downloads can keep their file; unfinished ones only have partial data, which is always removed.
    func confirmHttpRemoval(of record: HttpDownloadRecord, style: MvvmAlertStyle = .alert, source: MvvmPresentationSource? = nil,
                            perform: @escaping (_ deleteFile: Bool) -> Void)
    {
        var actions: [MvvmAlertAction] = []
        if record.status == .completed || record.status == .assembling {
            actions.append(.init(title: "Remove and Delete File", style: .destructive, action: { perform(true) }))
            actions.append(.init(title: "Remove, Keep File", style: .default, action: { perform(false) }))
        } else {
            actions.append(.init(title: %"common.delete", style: .destructive, action: { perform(true) }))
        }
        actions.append(.init(title: %"common.cancel", style: .cancel, isPrimary: true))
        alert(title: "Remove download?", message: record.filename, style: style, actions: actions, sourceView: source)
    }
}
