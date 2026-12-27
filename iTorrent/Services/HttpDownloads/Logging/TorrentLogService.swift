//
//  TorrentLogService.swift
//  iTorrent+
//
//  Torrent events for the log: every change of state, storage errors and removals. Progress is not logged.
//

import Combine
import LibTorrent
import MvvmFoundation

class TorrentLogService {
    private let disposeBag = DisposeBag()
    private var states: [String: String] = [:]
    @Injected private var torrentService: TorrentService

    init() {
        disposeBag.bind {
            torrentService.updateNotifier.sink { [unowned self] model in
                log(model)
            }
        }
    }
}

private extension TorrentLogService {
    func log(_ model: TorrentService.TorrentUpdateModel) {
        guard let handle = model.handle else {
            let old = model.oldSnapshot
            states[old.infoHashes.best.hex] = nil
            Log.torrent.info("Removed \(old.name)")
            return
        }

        let snapshot = handle.snapshot
        let key = snapshot.infoHashes.best.hex
        let state = Self.describe(snapshot.friendlyState)
        let before = states[key]
        guard before != state else { return }
        states[key] = state

        let line = before.map { "\(snapshot.name): \($0) -> \(state)" } ?? "\(snapshot.name): \(state)"
        if snapshot.friendlyState == .storageError {
            Log.torrent.error(line)
        } else if before == nil {
            Log.torrent.debug(line)
        } else {
            Log.torrent.info(line)
        }
    }

    static func describe(_ state: TorrentHandle.State) -> String {
        switch state {
        case .checkingFiles: "checking files"
        case .downloadingMetadata: "fetching metadata"
        case .downloading: "downloading"
        case .finished: "finished"
        case .seeding: "seeding"
        case .checkingResumeData: "checking resume data"
        case .paused: "paused"
        case .storageError: "storage error"
        @unknown default: "unknown"
        }
    }
}
