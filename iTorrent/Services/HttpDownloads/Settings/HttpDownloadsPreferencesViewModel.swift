//
//  HttpDownloadsPreferencesViewModel.swift
//  iTorrent+
//
//  Settings > Network > HTTP downloads. The values are the existing preference keys; HttpDownloadService already
//  passes every change on to the engine.
//

import Combine
import HttpDownloadCore
import MvvmFoundation
import UIKit

class HttpDownloadsPreferencesViewModel: BasePreferencesViewModel {
    required init() {
        super.init()
        reload()
    }

    private let preferences = PreferencesStorage.shared
}

private extension HttpDownloadsPreferencesViewModel {
    func reload() {
        title.send("HTTP downloads")

        var sections: [MvvmCollectionSectionModel] = []
        defer { self.sections.send(sections) }

        sections.append(.init(id: "limits", header: "Downloads", footer: "More connections can make a download faster but are harder on the server. A new default applies to downloads you add afterwards; each download can be changed in its details.") {
            PRButtonViewModel(with: .init(title: "Connections per download", value: preferences.$httpDefaultConnections.map { String($0) }.eraseToAnyPublisher(), accessories: [
                .popUpMenu(
                    .init(title: "Connections per download", children: HttpSettingsChoices.connectionsPerDownload.map { count in
                        choice(count, isCurrent: preferences.httpDefaultConnections == count) { [preferences] in preferences.httpDefaultConnections = count }
                    }), options: .init(tintColor: .tintColor)
                ),
            ]))
            PRButtonViewModel(with: .init(title: "Downloads at the same time", value: preferences.$httpMaxSimultaneousDownloads.map { String($0) }.eraseToAnyPublisher(), accessories: [
                .popUpMenu(
                    .init(title: "Downloads at the same time", children: HttpSettingsChoices.simultaneousDownloads.map { count in
                        choice(count, isCurrent: preferences.httpMaxSimultaneousDownloads == count) { [preferences] in preferences.httpMaxSimultaneousDownloads = count }
                    }), options: .init(tintColor: .tintColor)
                ),
            ]))
        })

        sections.append(.init(id: "security", header: "Security", footer: "Links that start with http:// are not encrypted. When this is off they are refused. HTTP downloads use mobile data only if \"Cellular\" is on in Settings > Network > Connection.") {
            PRSwitchViewModel(with: .init(title: "Allow plain HTTP", value: preferences.$httpAllowPlainHTTP.binding, isDangerous: true))
        })
    }

    func choice(_ count: Int, isCurrent: Bool, apply: @escaping () -> Void) -> UIAction {
        UIAction(title: "\(count)", state: isCurrent ? .on : .off) { _ in apply() }
    }
}
