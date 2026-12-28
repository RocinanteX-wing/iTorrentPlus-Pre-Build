//
//  AppDelegate+HttpDownloads.swift
//  iTorrent+
//

import UIKit

extension AppDelegate {
    /// Called from `application(_:didFinishLaunchingWithOptions:)`.
    func registerHttpDownloads() {
        HttpDownloadService.shared.start()
    }
}
