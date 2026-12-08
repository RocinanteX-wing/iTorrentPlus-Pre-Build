//
//  LinkCheckProgress.swift
//  iTorrent+
//
//  "Checking links..." alert for the add-links flow. Asking a slow server can take many seconds, but most links are
//  answered in a moment, so the alert only appears if the wait is noticeable. It can be cancelled.
//
//  Presenting and dismissing an alert must not overlap, so `finish` waits for a presentation that is still running.
//

import UIKit

@MainActor
final class LinkCheckProgress {
    private weak var host: UIViewController?
    private let alert: UIAlertController
    private var delayTask: Task<Void, Never>?
    private var isPresenting = false
    private var isPresented = false
    private var isFinished = false
    private var completion: (() -> Void)?
    /// Called when the person taps Cancel. Set right after the work it cancels has been started.
    var onCancel: (() -> Void)?

    init(host: UIViewController) {
        self.host = host
        alert = UIAlertController(title: "Checking links...", message: "Asking the servers what these links are.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: %"common.cancel", style: .cancel) { [weak self] _ in
            // UIKit has already removed the alert.
            self?.isPresented = false
            self?.isFinished = true
            self?.completion = nil
            self?.onCancel?()
        })
    }

    /// Starts the clock. The alert appears only if `finish` has not been called after `seconds`.
    func start(after seconds: Double = 0.4) {
        delayTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.isFinished, let host = self.host else { return }
            self.isPresenting = true
            host.present(self.alert, animated: false) { [weak self] in
                guard let self else { return }
                self.isPresenting = false
                self.isPresented = true
                if self.isFinished { self.dismissThenComplete() }
            }
        }
    }

    /// Runs `completion` as soon as the alert is gone (immediately if it never appeared).
    func finish(_ completion: @escaping () -> Void) {
        isFinished = true
        delayTask?.cancel()
        self.completion = completion
        if isPresenting { return }                 // the presentation callback continues from here
        if isPresented { dismissThenComplete() } else { complete() }
    }

    private func dismissThenComplete() {
        alert.dismiss(animated: true) { [weak self] in
            self?.isPresented = false
            self?.complete()
        }
    }

    private func complete() {
        let handler = completion
        completion = nil
        handler?()
    }
}
