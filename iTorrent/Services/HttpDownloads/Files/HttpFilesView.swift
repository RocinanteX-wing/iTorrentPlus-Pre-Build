//
//  HttpFilesView.swift
//  iTorrent+
//
//  The "Files" screen of an HTTP download, like the one of a torrent: the file with its progress, opened with the same
//  choices (Quick Look, media player, VLC), and a way to the downloads folder in the Files app.
//

import AVFoundation
import AVKit
import Combine
import HttpDownloadCore
import MvvmFoundation
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct HttpFileRow: Identifiable, Equatable {
    let url: URL
    let name: String
    /// "94.6 MB / 693 MB (13.65%)"
    let sizeText: String
    let segments: [Double]
    let isComplete: Bool

    var id: URL { url }
}

class HttpFilesViewModel: BaseViewModelWith<UUID>, ObservableObject, @unchecked Sendable {
    @Published var file: HttpFileRow?
    @Published var previewURL: URL?
    /// Set while the user is asked which player to use.
    @Published var choiceURL: URL?

    private var cancellables = Set<AnyCancellable>()

    override func prepare(with model: UUID) {
        HttpDownloadService.shared.records        // delivered on the main thread
            .sink { [weak self] records in self?.update(records.first { $0.id == model }) }
            .store(in: &cancellables)
    }

    private func update(_ record: HttpDownloadRecord?) {
        var row: HttpFileRow?
        if let record,
           let folder = HttpDownloadService.shared.downloadsDirectory,
           let name = record.finalFilename ?? record.targetFilename {
            let url = folder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                let percent = record.percentText.map { " (\($0))" } ?? ""
                row = HttpFileRow(url: url, name: name,
                                  sizeText: "\(record.downloadedText) / \(record.sizeText)\(percent)",
                                  segments: record.segmentProgress(),
                                  isComplete: record.status == .completed)
            }
        }
        if row != file { file = row }
    }

    /// The same choice of viewers as for a file of a torrent.
    @MainActor
    func open(_ url: URL) {
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true {
            previewURL = url
            return
        }
        Task { @MainActor in
            let playable = (try? await AVURLAsset(url: url).load(.isPlayable)) ?? false
            let vlcPlayable = await VLCPlayerViewModel.canOpenInVLC(url, timeoutMilliseconds: 300) != nil
            if playable, vlcPlayable {
                choiceURL = url
            } else if playable {
                play(url)
            } else if vlcPlayable {
                openInVLC(url)
            } else {
                previewURL = url
            }
        }
    }

    @MainActor
    func openInVLC(_ url: URL) {
        navigate(to: VLCPlayerViewModel.self, with: .init(url: url, torrentPair: nil),
                 by: .present(wrapInNavigation: true, from: nil, style: .fullScreen))
    }

    /// The system player, shared with the torrent files screen so that picture in picture works the same way.
    @MainActor
    func play(_ url: URL) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)

        let controller = AVPlayerViewController.resolve()
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.allowsPictureInPicturePlayback = true
        controller.player = AVPlayer(url: url)

        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .keyWindow
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(controller, animated: true) { controller.player?.play() }
    }

    @MainActor
    func openFolder() {
        guard let folder = HttpDownloadService.shared.downloadsDirectory,
              let encoded = folder.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "shareddocuments://\(encoded)")
        else { return }
        UIApplication.shared.open(url)
    }
}

struct HttpFilesView<VM: HttpFilesViewModel>: MvvmSwiftUIViewProtocol {
    @ObservedObject var viewModel: VM
    var title: String = %"details.actions.files"

    init(viewModel: VM) {
        self.viewModel = viewModel
    }

    var body: some View {
        List {
            Section {
                if let file = viewModel.file {
                    row(file)
                } else {
                    Text("There is no file yet. It appears when the download starts.")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Button {
                    viewModel.openFolder()
                } label: {
                    Label("Open folder in Files", systemImage: "folder")
                }
            }
        }
        .quickLookPreview($viewModel.previewURL)
        .confirmationDialog(%"details.files.previewMode", isPresented: isChoosing, titleVisibility: .visible,
                            presenting: viewModel.choiceURL) { url in
            Button(%"details.files.quickLookPreview") { viewModel.previewURL = url }
            Button(%"details.files.mediaPlayerPreview") { viewModel.play(url) }
            Button(%"details.files.vlcMediaPlayerPreview") { viewModel.openInVLC(url) }
        }
    }

    private var isChoosing: Binding<Bool> {
        Binding(get: { viewModel.choiceURL != nil }, set: { if !$0 { viewModel.choiceURL = nil } })
    }

    private func row(_ file: HttpFileRow) -> some View {
        Button {
            viewModel.open(file.url)
        } label: {
            HStack(spacing: 12) {
                Image(uiImage: UIImage.icon(forFileURL: file.url))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text(file.name)
                        .font(.headline)
                        .lineLimit(2)
                    Text(file.sizeText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    SegmentedProgressView(progress: .constant(file.segments))
                        .frame(height: 4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if VLCPlayerViewModel.canOpenInVLCSync(file.url) != nil {
                Button(%"details.files.openVlcMediaPlayer") { viewModel.openInVLC(file.url) }
            }
            if file.isComplete {
                ShareLink(item: file.url)
            }
        }
    }
}
