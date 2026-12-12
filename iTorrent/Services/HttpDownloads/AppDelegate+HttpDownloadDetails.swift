//
//  AppDelegate+HttpDownloadDetails.swift
//  iTorrent+
//
//  Opens the details screen of an HTTP download from outside the list (a tap on its Live Activity).
//  Same approach as AppDelegate.showTorrentDetailScreen.
//

import MvvmFoundation
import UIKit

extension AppDelegate {
    static func showHttpDownloadDetailScreen(id: UUID) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.keyWindow,
              let viewController = window.rootViewController
        else { return }

        // If the same screen is already shown, do not show another one
        if let svc = viewController as? UISplitViewController,
           let mvvmVC = svc.detailNavigationController?.topViewController as? any MvvmViewControllerProtocol,
           let viewModel = mvvmVC.viewModel as? HttpDownloadDetailsViewModel,
           viewModel.downloadID == id
        { return }

        let vc = HttpDownloadDetailsViewModel(with: id).resolveVC()
        viewController.navigate(to: vc, by: .detail(asRoot: true))
    }
}
