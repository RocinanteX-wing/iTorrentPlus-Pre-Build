//
//  HttpDownloadDetailsViewModel.swift
//  iTorrent+
//
//  The details screen of an HTTP download. It is laid out like the torrent details screen (TorrentDetailsViewModel)
//  and uses the same cells: State, Speed, Downloading (connections and the segmented progress), Info, Transfer, Actions.
//
//  Everything here runs on the main thread (the records arrive there), which is why the class can be marked Sendable.
//

import Combine
import HttpDownloadCore
import LibTorrent
import MvvmFoundation
import UIKit

class HttpDownloadDetailsViewModel: BaseCollectionViewModelWith<UUID>, @unchecked Sendable {
    private(set) var downloadID = UUID()

    @Published var title: String = ""
    @Published var canResume: Bool = false
    @Published var canPause: Bool = false
    @Published var canRetry: Bool = false
    @Published var isFinished: Bool = false

    let dismissSignal = PassthroughSubject<Void, Never>()

    private var record: HttpDownloadRecord?
    private var statistics: DownloadStatistics?
    private var layout: Layout?
    private var connectionsInMenu: Int?
    private var isRefreshingStatistics = false

    /// What decides which rows exist. The sections are rebuilt only when this changes; everything else just updates the rows.
    fileprivate struct Layout: Equatable {
        var showsSpeed: Bool
        var showsProblem: Bool
        var canChangeConnections: Bool
        var showsPriorities: Bool
    }

    override func prepare(with model: UUID) {
        downloadID = model

        sourceModel.longPressAction = { [unowned self] in
            guard let record else { return }
            UIPasteboard.general.string = record.originalURL.absoluteString
            alertWithTimer(message: "Link copied")
        }
        fileNameModel.longPressAction = { [unowned self] in
            UIPasteboard.general.string = fileNameModel.detail
            alertWithTimer(message: "File name copied")
        }
        problemModel.longPressAction = { [unowned self] in
            UIPasteboard.general.string = problemModel.detail
            alertWithTimer(message: "Copied")
        }

        record = HttpDownloadService.shared.record(for: model)
        title = record?.filename ?? ""
        update()

        let id = model
        disposeBag.bind {
            HttpDownloadService.shared.records
                .receive(on: DispatchQueue.main)
                .sink { [unowned self] records in
                    guard let latest = records.first(where: { $0.id == id }) else {
                        dismissSignal.send()
                        return
                    }
                    record = latest
                    update()
                    refreshStatistics()
                }
        }
    }

    // MARK: Rows

    private let stateModel = DetailCellViewModel(title: %"details.state")
    private let problemModel = DetailCellViewModel(title: "Reason", spacer: 80)

    private let downloadModel = DetailCellViewModel(title: %"details.speed.download")
    private let averageModel = DetailCellViewModel(title: "Average")
    private let timeLeftModel = DetailCellViewModel(title: %"details.speed.timeRemains")

    private lazy var connectionsMenuModel = MenuButtonCellViewModel(with: .init(title: "Connections", isBold: true, dismissSelection: { [weak self] in self?.dismissSelection.send() }))
    private lazy var prioritiesMenuModel = MenuButtonCellViewModel(with: .init(title: %"details.downloading.downloadPriorities", isBold: true, dismissSelection: { [weak self] in self?.dismissSelection.send() }))
    private var prioritiesInMenu: DownloadPriorities?
    private let progressModel = TorrentDetailProgressCellViewModel(title: %"details.downloading.progress")

    private let sourceModel = DetailCellViewModel(title: "Source", spacer: 80)
    private let fileNameModel = DetailCellViewModel(title: "File name", spacer: 80)
    private let securityModel = DetailCellViewModel(title: "Connection")
    private let resumeSupportModel = DetailCellViewModel(title: "Resumable")
    private let addedModel = DetailCellViewModel(title: %"details.info.added")

    private let sizeModel = DetailCellViewModel(title: "Size")
    private let completedModel = DetailCellViewModel(title: %"details.transfer.completed")
    // Not "Progress": rows are identified by their title, and the progress cell above already has that title.
    private let percentModel = DetailCellViewModel(title: "Percent")
    private let activeConnectionsModel = DetailCellViewModel(title: "Active connections")
    private let partsModel = DetailCellViewModel(title: "Parts")
    private let retriesModel = DetailCellViewModel(title: "Retries")
    private let activeTimeModel = DetailCellViewModel(title: "Active time")

    private lazy var filesModel = DetailCellViewModel(title: %"details.actions.files") { [unowned self] in
        navigate(to: HttpFilesViewModel.self, with: downloadID, by: .show)
    }
}

// MARK: - Actions
extension HttpDownloadDetailsViewModel {
    func resume() {
        run { try await HttpDownloadService.shared.resume($0) }
    }

    func pause() {
        run { try await HttpDownloadService.shared.pause($0) }
    }

    func retry() {
        run { try await HttpDownloadService.shared.retry($0) }
    }

    func removeDownload(from source: MvvmPresentationSource) {
        guard let record else { return }
        confirmHttpRemoval(of: record, style: .actionSheet, source: source) { [weak self] deleteFile in
            self?.run { try await HttpDownloadService.shared.remove($0, deleteFiles: deleteFile) }
        }
    }

    /// The finished file, once there is one.
    var fileURL: URL? {
        guard let record, record.status == .completed, let name = record.finalFilename,
              let folder = HttpDownloadService.shared.downloadsDirectory
        else { return nil }
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var linkURL: URL? { record?.originalURL }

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

    private func togglePriority(_ keyPath: WritableKeyPath<DownloadPriorities, Bool>) {
        guard var value = record.map({ $0.priorities ?? DownloadPriorities() }) else { return }
        value[keyPath: keyPath].toggle()
        let chosen = value
        run { try await HttpDownloadService.shared.setPriorities(chosen, for: $0) }
    }

    private func setConnections(_ count: Int) {
        run { try await HttpDownloadService.shared.setConnections(count, for: $0) }
    }
}

// MARK: - Data
private extension HttpDownloadDetailsViewModel {
    func update() {
        guard let record else { return }

        title = record.filename
        canResume = record.status.httpCanResume
        canPause = record.status.httpCanPause
        canRetry = record.status.httpCanRetry
        isFinished = record.status == .completed

        stateModel.detail = record.stateName
        problemModel.detail = record.problemDescription ?? ""

        downloadModel.detail = (statistics?.speedText) ?? "0 B/s"
        averageModel.detail = (statistics?.averageSpeedText) ?? "0 B/s"
        timeLeftModel.detail = (statistics?.etaText) ?? %"time.infinity"

        connectionsMenuModel.value = NSAttributedString(string: "\(record.connectionCount)")
        if connectionsInMenu != record.connectionCount {
            connectionsInMenu = record.connectionCount
            connectionsMenuModel.menu = makeConnectionsMenu(current: record.connectionCount)
        }
        let priorities = record.priorities ?? DownloadPriorities()
        if prioritiesInMenu != priorities {
            prioritiesInMenu = priorities
            prioritiesMenuModel.value = Self.priorityValue(priorities)
            prioritiesMenuModel.menu = makePrioritiesMenu(current: priorities)
        }
        progressModel.progress = record.fractionCompleted ?? (record.status == .completed ? 1 : 0)
        progressModel.segmentedProgress = record.segmentProgress()

        sourceModel.detail = record.sourceText
        fileNameModel.detail = record.finalFilename ?? record.filename
        securityModel.detail = record.isInsecure ? "Not encrypted (HTTP)" : "Encrypted (HTTPS)"
        switch record.acceptsRanges {
        case .some(true): resumeSupportModel.detail = %"common.yes"
        case .some(false): resumeSupportModel.detail = %"common.no"
        case .none: resumeSupportModel.detail = "Unknown"
        }
        addedModel.detail = Self.dateFormatter.string(from: record.createdAt)

        sizeModel.detail = record.sizeText
        completedModel.detail = record.downloadedText
        percentModel.detail = record.percentText ?? "Unknown"
        if let statistics {
            activeConnectionsModel.detail = "\(statistics.activeConnections) / \(statistics.configuredConnections)"
            partsModel.detail = "\(statistics.chunksDone) / \(statistics.chunksTotal)"
            retriesModel.detail = "\(statistics.retryCount)"
            activeTimeModel.detail = statistics.activeTimeText
        } else {
            activeConnectionsModel.detail = "0 / \(record.connectionCount)"
            partsModel.detail = "\(record.chunksDone) / \(record.chunks.count)"
            retriesModel.detail = "\(record.retryCount)"
            activeTimeModel.detail = "0s"
        }

        let newLayout = Layout(showsSpeed: record.status.httpLiveActivityPhase == .downloading,
                               showsProblem: record.problemDescription != nil,
                               canChangeConnections: record.status != .completed && record.status != .assembling,
                               // Only a download fetched in pieces has an order to choose.
                               showsPriorities: record.status != .completed && record.acceptsRanges == true && record.chunks.count > 1)
        if newLayout != layout {
            layout = newLayout
            reload(with: newLayout)
        }
    }

    func reload(with layout: Layout) {
        var sections: [MvvmCollectionSectionModel] = []
        defer { self.sections = sections }
        defer {
            #if DEBUG
            // Rows are identified by their hash (their title). Two rows with the same title would make the collection view drop one.
            let hashes = sections.flatMap(\.items).map { $0.hashValue }
            assert(Set(hashes).count == hashes.count, "two rows of the HTTP details screen have the same identity")
            #endif
        }

        sections.append(.init(id: "state") {
            stateModel
            if layout.showsProblem {
                problemModel
            }
        })

        if layout.showsSpeed {
            sections.append(.init(id: "speed", header: %"details.speed") {
                downloadModel
                averageModel
                timeLeftModel
            })
        }

        sections.append(.init(id: "download", header: %"details.downloading") {
            if layout.canChangeConnections {
                connectionsMenuModel
            }
            if layout.showsPriorities {
                prioritiesMenuModel
            }
            progressModel
        })

        sections.append(.init(id: "info", header: %"details.info") {
            sourceModel
            fileNameModel
            securityModel
            resumeSupportModel
            addedModel
        })

        sections.append(.init(id: "transfer", header: %"details.transfer") {
            sizeModel
            completedModel
            percentModel
            activeConnectionsModel
            partsModel
            retriesModel
            activeTimeModel
        })

        sections.append(.init(id: "actions", header: %"details.actions") {
            filesModel
        })
    }

    /// The same two switches, pictures and texts as on a torrent.
    func makePrioritiesMenu(current: DownloadPriorities) -> UIMenu {
        UIMenu(options: [], children: [
            UIAction(title: %"details.downloading.sequential", image: .numbersCapsule, attributes: [.keepsMenuPresented],
                     state: current.sequential ? .on : .off) { [weak self] _ in
                self?.togglePriority(\.sequential)
            },
            UIAction(title: %"details.downloading.firstAndLast", image: .arrowLeftAndRightCapsule, attributes: [.keepsMenuPresented],
                     state: current.firstAndLast ? .on : .off) { [weak self] _ in
                self?.togglePriority(\.firstAndLast)
            },
        ])
    }

    static func priorityValue(_ priorities: DownloadPriorities) -> NSAttributedString {
        let images: [UIImage] = (priorities.sequential ? [.numbersCapsule] : [])
            + (priorities.firstAndLast ? [.arrowLeftAndRightCapsule] : [])
        guard !images.isEmpty else { return NSAttributedString(string: "None") }
        let result = NSMutableAttributedString()
        for image in images {
            if result.length > 0 { result.append(NSAttributedString(string: " ")) }
            let attachment = NSTextAttachment()
            attachment.image = image.withRenderingMode(.alwaysTemplate)
            result.append(NSAttributedString(attachment: attachment))
        }
        return result
    }

    func makeConnectionsMenu(current: Int) -> UIMenu {
        UIMenu(title: "Connections", options: [], children: HttpSettingsChoices.connectionsPerDownload.map { count in
            UIAction(title: "\(count)", state: count == current ? .on : .off) { [weak self] _ in
                self?.setConnections(count)
            }
        })
    }

    /// Speed, parts and connections come from the engine (it already averages speed and knows about pauses).
    func refreshStatistics() {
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
        update()
    }

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM/yyyy"
        return formatter
    }()
}
