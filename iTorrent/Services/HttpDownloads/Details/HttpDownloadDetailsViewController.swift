//
//  HttpDownloadDetailsViewController.swift
//  iTorrent+
//
//  Same screen shape as TorrentDetailsViewController: share button at the top, play / pause / retry and delete in the
//  bottom bar. The rows come from HttpDownloadDetailsViewModel.
//

import Combine
import Foundation
import MvvmFoundation
import SwiftUI

class HttpDownloadDetailsViewController<VM: HttpDownloadDetailsViewModel>: BaseCollectionViewController<VM> {
    private let shareButton = UIBarButtonItem(title: %"common.share", image: .init(systemName: "square.and.arrow.up"))
    private let playButton = UIBarButtonItem()
    private let pauseButton = UIBarButtonItem()
    private let retryButton = UIBarButtonItem()
    private let deleteButton = UIBarButtonItem()

    override var useMarqueeLabel: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = viewModel.title
        navigationItem.largeTitleDisplayMode = .never

        disposeBag.bind {
            viewModel.dismissSignal.sink { [unowned self] _ in
                guard !((splitViewController as? BaseSplitViewController)?.showEmptyDetail() ?? false)
                else { return }

                pop(animated: true, sender: self)
            }

            viewModel.$canResume.sink { [unowned self] canResume in
                if #unavailable(iOS 26) {
                    playButton.isEnabled = canResume
                }
            }

            viewModel.$canPause.sink { [unowned self] canPause in
                if #unavailable(iOS 26) {
                    pauseButton.isEnabled = canPause
                }
            }

            viewModel.$canRetry.sink { [unowned self] canRetry in
                if #unavailable(iOS 26) {
                    retryButton.isEnabled = canRetry
                }
            }

            viewModel.$isFinished.sink { [unowned self] _ in
                updateShareMenu()
            }

            Publishers.CombineLatest3(viewModel.$canResume, viewModel.$canPause, viewModel.$canRetry)
                .debounce(for: .milliseconds(1), scheduler: UIScheduler.shared)
                .sink { [unowned self] _, _, _ in
                    reloadToolbar()
                }
        }

        playButton.primaryAction = .init(title: %"details.start", image: .init(systemName: "play.fill"), handler: { [unowned self] _ in
            viewModel.resume()
        })

        pauseButton.primaryAction = .init(title: %"details.pause", image: .init(systemName: "pause.fill"), handler: { [unowned self] _ in
            viewModel.pause()
        })

        retryButton.primaryAction = .init(title: "Retry", image: .init(systemName: "arrow.clockwise"), handler: { [unowned self] _ in
            viewModel.retry()
        })

        deleteButton.primaryAction = .init(title: %"common.delete", image: .init(systemName: "trash"), handler: { [unowned self] _ in
            viewModel.removeDownload(from: .barItem(deleteButton))
        })

        updateShareMenu()
        navigationItem.trailingItemGroups = [.fixedGroup(items: [shareButton])]

        reloadToolbar()
    }
}

private extension HttpDownloadDetailsViewController {
    /// "Share file" only makes sense once the file exists, so the menu is rebuilt when the download finishes.
    func updateShareMenu() {
        shareButton.menu = .init(title: %"common.share", children: [
            UIAction(title: "Share file", image: .init(systemName: "doc"), attributes: viewModel.isFinished ? [] : .disabled, handler: { [unowned self] _ in
                guard let url = viewModel.fileURL else { return }
                share(url)
            }),
            UIAction(title: "Share link", image: .init(systemName: "link"), handler: { [unowned self] _ in
                guard let url = viewModel.linkURL else { return }
                share(url)
            })
        ])
    }

    func share(_ item: URL) {
        let controller = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        controller.popoverPresentationController?.barButtonItem = shareButton
        controller.popoverPresentationController?.permittedArrowDirections = .any
        present(controller, animated: true)
    }

    var fixedSpacing: UIBarButtonItem {
        let item = UIBarButtonItem(barButtonSystemItem: .fixedSpace, target: nil, action: nil)
        item.width = 44
        return item
    }

    func reloadToolbar() {
        if #available(iOS 26, visionOS 99999, *) {
            toolbarItems = [
                viewModel.canResume ? playButton : nil,
                viewModel.canPause ? pauseButton : nil,
                viewModel.canRetry ? retryButton : nil,
                .init(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
                deleteButton
            ].compactMap { $0 }
        } else {
            toolbarItems = [
                playButton,
                fixedSpacing,
                pauseButton,
                fixedSpacing,
                retryButton,
                .init(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
                deleteButton
            ]
        }
    }
}
