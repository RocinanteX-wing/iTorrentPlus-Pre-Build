//
//  HttpLiveActivityService.swift
//  iTorrent+
//
//  Live Activities (lock screen and Dynamic Island) for HTTP downloads. It uses the same activity and the same widget as
//  torrents (ProgressWidgetAttributes); the activity's identity is the download's id instead of an info hash, which is
//  also how a tap on it finds the download (see SceneDelegate+URLProcessing).
//
//  An activity exists exactly while the engine is working on a download (HttpLiveActivityPlanner decides that, with tests).
//  Updates are limited to one per second. They happen while the app runs; with the app suspended the activity keeps
//  its last values until the app wakes again (see BackgroundService for when HTTP downloads keep the app awake).
//

#if canImport(ActivityKit)
@preconcurrency import ActivityKit
#endif

import Combine
import HttpDownloadCore
import MvvmFoundation
import UIKit

actor HttpLiveActivityService {
    init() {
        disposeBag.bind {
#if canImport(ActivityKit)
            HttpDownloadService.shared.records
                .sink { [unowned self] records in
                    // Ending an activity may happen while the app is going to sleep: ask for execution time first.
                    let existing = Set(Activity<ProgressWidgetAttributes>.activities.map(\.attributes.hash))
                    let needsDismissal = HttpLiveActivityPlanner.plan(records: records, existing: existing).contains {
                        if case .end = $0 { return true }
                        return false
                    }
                    let backgroundTask = needsDismissal ? LiveActivityBackgroundTask() : nil
                    Task {
                        defer { backgroundTask?.end() }
                        await process(records)
                    }
                }
#endif
        }
    }

    /// At most one update per second (the engine reports about four times a second; the system limits how often an activity may update too).
    private static let minimumUpdateInterval: TimeInterval = 1
    private static let staleInterval: TimeInterval = 30
    private var throttleMap: [String: Date] = [:]
    private let disposeBag = DisposeBag()
}

#if canImport(ActivityKit)
private extension HttpLiveActivityService {
    func process(_ records: [HttpDownloadRecord]) async {
        guard #available(iOS 16.1, *), ActivityAuthorizationInfo().areActivitiesEnabled
        else { return }

        var activities: [String: Activity<ProgressWidgetAttributes>] = [:]
        for activity in Activity<ProgressWidgetAttributes>.activities {
            activities[activity.attributes.hash] = activity
        }

        for action in HttpLiveActivityPlanner.plan(records: records, existing: Set(activities.keys)) {
            switch action {
            case .start(let id):
                guard let record = records.first(where: { $0.id == id }) else { continue }
                await start(record)
            case .update(let id):
                guard let record = records.first(where: { $0.id == id }), let activity = activities[id.uuidString] else { continue }
                await update(activity, with: record)
            case .end(let key):
                guard let activity = activities[key] else { continue }
                await end(activity)
            }
        }
    }

    @available(iOS 16.1, *)
    func start(_ record: HttpDownloadRecord) async {
        let attributes = ProgressWidgetAttributes(hash: record.id.uuidString)
        let state = await contentState(for: record)

        do {
            _ = try Activity<ProgressWidgetAttributes>.request(attributes: attributes, contentState: state, pushType: .none)
            throttleMap[attributes.hash] = .now
        } catch {
            Log.http.warning("Live Activity could not be started: \(error.localizedDescription)")
        }
    }

    @available(iOS 16.1, *)
    func update(_ activity: Activity<ProgressWidgetAttributes>, with record: HttpDownloadRecord) async {
        if let date = throttleMap[activity.attributes.hash],
           Date.now.timeIntervalSince(date) < Self.minimumUpdateInterval
        { return }

        let state = await contentState(for: record)
        if #available(iOS 16.2, *) {
            await activity.update(.init(state: state, staleDate: .now + Self.staleInterval, relevanceScore: state.state.relevanceScore))
        } else {
            await activity.update(using: state)
        }

        throttleMap[activity.attributes.hash] = .now
    }

    @available(iOS 16.1, *)
    func end(_ activity: Activity<ProgressWidgetAttributes>) async {
        await activity.end(dismissalPolicy: .immediate)
        throttleMap[activity.attributes.hash] = nil
    }

    func contentState(for record: HttpDownloadRecord) async -> ProgressWidgetAttributes.ContentState {
        let statistics = await HttpDownloadService.shared.statistics(for: record.id)
        let color = PreferencesStorage.shared.tintColor
        let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: true)

        return .init(name: record.filename,
                     state: record.status.liveActivityState,
                     progress: record.fractionCompleted ?? 0,
                     downSpeed: statistics?.displaySpeed ?? 0,
                     upSpeed: 0,
                     timeRemainig: statistics?.etaText ?? %"time.infinity",
                     timeStamp: Date(),
                     color: data,
                     isDownloadOnly: true)
    }
}

private extension UnifiedStatus {
    /// The widget already has a look for each of these states; HTTP downloads borrow the closest one.
    var liveActivityState: ProgressWidgetAttributes.State {
        switch httpLiveActivityPhase {
        case .fetchingMetadata: return .downloadingMetadata
        case .downloading: return .downloading
        case .finishing: return .checkingFiles
        case nil: return .paused
        }
    }
}

private extension ProgressWidgetAttributes.State {
    var relevanceScore: Double {
        switch self {
        case .downloading: return 5
        case .downloadingMetadata: return 3
        case .checkingFiles: return 2
        default: return 0
        }
    }
}
#endif
