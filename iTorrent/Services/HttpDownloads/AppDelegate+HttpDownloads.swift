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

    /// iOS calls this when background transfers need attention (for example after the app was relaunched by the system).
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        HttpDownloadService.shared.handleBackgroundEvents(identifier: identifier, completionHandler: completionHandler)
    }
}
