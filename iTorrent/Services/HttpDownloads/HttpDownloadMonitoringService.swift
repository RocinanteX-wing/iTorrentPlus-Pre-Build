//
//  HttpDownloadMonitoringService.swift
//  iTorrent+
//
//  "Download finished" notifications for HTTP downloads: the counterpart of TorrentMonitoringService's checkDoneNotification.
//  Same setting (Settings > Notifications > On loading finished), same texts, same trigger and badge. The notification carries
//  the download's id where a torrent's carries its hash; AppDelegate+Notifications opens the matching details screen on a tap.
//
//  Which downloads count as "just finished" is decided by HttpCompletionDetector (tested): a download that was not finished the
//  last time we looked. Downloads seen for the first time (the queue is loaded at launch) never notify.
//

import Combine
import HttpDownloadCore
import MvvmFoundation
import UIKit
import UserNotifications

class HttpDownloadMonitoringService {
    private let disposeBag = DisposeBag()
    private var lastStatuses: [UUID: UnifiedStatus] = [:]

    init() {
        disposeBag.bind {
            HttpDownloadService.shared.records
                .sink { [unowned self] records in
                    for record in HttpCompletionDetector.newlyCompleted(previous: lastStatuses, records: records) {
                        notifyDone(record)
                    }
                    lastStatuses = HttpCompletionDetector.statuses(of: records)
                }
        }
    }
}

private extension HttpDownloadMonitoringService {
    func notifyDone(_ record: HttpDownloadRecord) {
        guard PreferencesStorage.shared.isDownloadNotificationsEnabled else { return }

        let content = UNMutableNotificationContent()

        let identifier = record.id.uuidString
        content.title = %"notification.done.title"
        content.body = %"notification.done.message_\(record.filename)"
        content.sound = UNNotificationSound.default
        content.userInfo = ["hash": identifier]

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request)
        DispatchQueue.main.async {
            UIApplication.shared.applicationIconBadgeNumber += 1
        }
    }
}
