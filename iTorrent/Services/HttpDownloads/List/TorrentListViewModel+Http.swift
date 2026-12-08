//
//  TorrentListViewModel+Http.swift
//  iTorrent+
//
//  Puts HTTP downloads into the main list next to torrents. Nothing here runs while there are no HTTP downloads:
//  TorrentListViewModel uses its original code for torrent-only lists.
//

import Combine
import HttpDownloadCore
import LibTorrent
import MvvmFoundation

/// Everything the list is built from.
struct TorrentListSource {
    var torrents: [TorrentHandle]
    var http: [HttpListEntry]
}

extension HttpListGroup {
    /// HTTP downloads share the torrent list's filter chips and groups: downloading, paused and done.
    var torrentState: TorrentHandle.State {
        switch self {
        case .downloading: return .downloading
        case .paused: return .paused
        case .finished: return .finished
        }
    }
}

extension TorrentListViewModel {
    /// Torrents plus the structural part of the HTTP queue. Delivered on the main thread; HTTP progress does not
    /// pass through here, only changes that move or add/remove a row.
    static var listSource: AnyPublisher<TorrentListSource, Never> {
        Publishers.CombineLatest(
            TorrentService.shared.$torrents.map { Array($0.values) },
            HttpDownloadService.shared.listEntries
        )
        .map { torrents, http in TorrentListSource(torrents: torrents, http: http) }
        .eraseToAnyPublisher()
    }

    /// How many HTTP downloads fall under each filter chip.
    func httpFilterCounts() -> [TorrentHandle.State: Int] {
        var counts: [TorrentHandle.State: Int] = [:]
        for record in HttpDownloadService.shared.currentRecords {
            counts[record.status.httpListGroup.torrentState, default: 0] += 1
        }
        return counts
    }

    /// The list when at least one HTTP download exists: the same sorting, filter and grouping rules as for torrents,
    /// applied to both kinds together.
    func makeMixedSections(torrents: [TorrentHandle],
                           http: [HttpListEntry],
                           sorting: Sort,
                           reverced: Bool,
                           isGrouping: Bool,
                           sortingArray: [TorrentHandle.State],
                           filter: TorrentHandle.State?,
                           searchPresented: Bool) -> [MvvmCollectionSectionModel]
    {
        enum Row {
            case torrent(TorrentHandle)
            case http(HttpListEntry)
        }
        typealias Keyed = (row: Row, key: ListSortKey, state: TorrentHandle.State)

        var rows: [Keyed] = []
        for torrent in torrents {
            let snapshot = torrent.snapshot
            let key = ListSortKey(name: snapshot.name,
                                  creationDate: snapshot.creationDate ?? Date(),
                                  addedDate: torrent.metadata.dateAdded,
                                  size: snapshot.totalWanted)
            rows.append((row: .torrent(torrent), key: key, state: snapshot.friendlyState))
        }
        for entry in http {
            rows.append((row: .http(entry), key: entry.sortKey, state: entry.group.torrentState))
        }

        let field = sorting.listSortField
        rows.sort { ListOrdering.precedes($0.key, $1.key, by: field) }
        if reverced { rows.reverse() }

        func makeItem(_ row: Row) -> MvvmViewModel {
            switch row {
            case .torrent(let handle):
                let vm = TorrentListItemViewModel(with: handle)
                vm.setNavigationService { [weak self] in self?.navigationService?() }
                return vm
            case .http(let entry):
                let vm = HttpDownloadListItemViewModel(with: entry)
                vm.setNavigationService { [weak self] in self?.navigationService?() }
                return vm
            }
        }

        if isGrouping {
            let groups = Dictionary(grouping: rows, by: { $0.state })
            return groups.sorted { (sortingArray.firstIndex(of: $0.key) ?? -1) < (sortingArray.firstIndex(of: $1.key) ?? -1) }.map { group in
                MvvmCollectionSectionModel(id: group.key.name, header: group.key.name, style: .platformPlain, items: group.value.map { makeItem($0.row) })
            }
        } else {
            updateFilterNames()
            let visible = rows.filter { entry in
                guard filter != nil && !searchPresented else { return true }
                return entry.state == filter
            }
            return [.init(id: "torrents", style: .platformPlain, showsSeparators: true, items: visible.map { makeItem($0.row) })]
        }
    }
}

private extension TorrentListViewModel.Sort {
    var listSortField: ListSortField {
        switch self {
        case .alphabetically: return .name
        case .creationDate: return .creationDate
        case .addedDate: return .addedDate
        case .size: return .size
        }
    }
}
