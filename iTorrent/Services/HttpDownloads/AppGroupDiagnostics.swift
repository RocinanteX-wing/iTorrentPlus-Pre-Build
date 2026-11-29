//
//  AppGroupDiagnostics.swift
//  iTorrent+
//
//  Finds out which App Group, if any, this installation can really use.
//

import HttpDownloadCore
import Foundation

/// Sideloading tools may rename bundle IDs and App Groups when they re-sign the app, so the group compiled into
/// the project is not guaranteed to match the signed entitlement. The resolver asks the embedded provisioning
/// profile first.
///
/// Deliberately NOT used for `UserDefaults.itorrentGroup`: all existing iTorrent preferences live in that suite,
/// and switching its name would make them appear to reset. The resolved group is for new features (the share
/// and Safari extensions in Phase 5) and for diagnostics.
enum AppGroupDiagnostics {
    static let configuredIdentifier = "group.com.rocinantexwing.itorrentenhanced"

    static func resolve() -> AppGroupResolution? {
        AppGroupResolver(
            configuredDefault: configuredIdentifier,
            bundleIdentifier: Bundle.main.bundleIdentifier,
            profileData: {
                Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
                    .flatMap { try? Data(contentsOf: $0) }
            },
            containerProvider: { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
        ).resolve()
    }
}
