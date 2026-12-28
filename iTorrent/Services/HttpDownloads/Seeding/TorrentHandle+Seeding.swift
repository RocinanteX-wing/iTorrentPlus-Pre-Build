//
//  TorrentHandle+Seeding.swift
//  iTorrent+
//
//  "Stop on download finish" also for torrents that are found seeding (after a restart, after a re-check), not only at
//  the moment a download finishes. A finished torrent that the user resumes keeps seeding.
//

import HttpDownloadCore // re-exports DownloadSupport
import LibTorrent

extension TorrentHandle {
    /// Seeding although "Stop on download finish" is on and the user did not ask for it.
    var mustStopSeeding: Bool {
        PreferencesStorage.shared.stopSeedingOnFinish
            && snapshot.friendlyState == .seeding
            && !SeedingConsent.shared.allows(snapshot.infoHashes.best.hex)
    }

    /// Resume pressed by the user. For a finished torrent this means: seed it.
    func resumeByUser() {
        if snapshot.friendlyState == .finished {
            SeedingConsent.shared.allow(snapshot.infoHashes.best.hex)
        }
        resume()
    }

    func forgetSeedingChoice() {
        SeedingConsent.shared.forget(snapshot.infoHashes.best.hex)
    }
}
