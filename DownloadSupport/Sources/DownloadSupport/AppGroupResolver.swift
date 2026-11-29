import Foundation

/// The App Group an app or extension can actually use at run time.
public struct AppGroupResolution: Equatable, Sendable {
    public enum Source: String, Sendable {
        /// Listed in the app's embedded provisioning profile (what the signing tool really granted).
        case provisioningProfile
        /// `group.<bundle identifier>` (some sideloading tools rename both consistently).
        case derivedFromBundleIdentifier
        /// The identifier the project was built with.
        case configuredDefault
    }
    public var identifier: String
    public var source: Source
    public var containerURL: URL
}

/// Finds a *usable* App Group at run time.
///
/// Sideloading tools may replace bundle identifiers and App Group identifiers (for example by appending the
/// developer team ID), so a group name compiled into the app can silently stop matching the entitlement it was
/// signed with. The resolver therefore tries, in order: groups named in the embedded provisioning profile,
/// `group.<bundle id>`, and the configured default, and returns the first one whose shared container exists.
/// Returning nil means "no App Group available": callers must degrade gracefully, never crash or block.
public struct AppGroupResolver {
    public let configuredDefault: String
    public let bundleIdentifier: String?
    private let profileData: () -> Data?
    private let containerProvider: (String) -> URL?

    /// Bundle-ID suffixes of this app's own extensions; stripped so the extension finds its host's group.
    public static let extensionSuffixes: Set<String> = ["ProgressWidget", "ShareExtension", "SafariWebExtension"]

    public init(configuredDefault: String, bundleIdentifier: String?,
                profileData: @escaping () -> Data?, containerProvider: @escaping (String) -> URL?) {
        self.configuredDefault = configuredDefault
        self.bundleIdentifier = bundleIdentifier
        self.profileData = profileData
        self.containerProvider = containerProvider
    }

    /// Candidate identifiers in the order they are tried (duplicates removed).
    public func candidates() -> [(identifier: String, source: AppGroupResolution.Source)] {
        var out: [(String, AppGroupResolution.Source)] = []
        func add(_ id: String, _ source: AppGroupResolution.Source) {
            if !id.isEmpty, !out.contains(where: { $0.0 == id }) { out.append((id, source)) }
        }
        if let data = profileData() {
            let groups = AppGroupResolver.groups(inProvisioningProfile: data)
            let related = groups.filter { $0.hasPrefix(configuredDefault) }
            // Related groups first; if the tool renamed the group completely, accept a profile that holds exactly one.
            let chosen = related.isEmpty && groups.count == 1 ? groups : related
            for g in chosen { add(g, .provisioningProfile) }
        }
        if let id = bundleIdentifier { add(AppGroupResolver.derivedGroup(fromBundleIdentifier: id), .derivedFromBundleIdentifier) }
        add(configuredDefault, .configuredDefault)
        return out
    }

    public func resolve() -> AppGroupResolution? {
        for (id, source) in candidates() {
            if let url = containerProvider(id) {
                return AppGroupResolution(identifier: id, source: source, containerURL: url)
            }
        }
        return nil
    }

    /// `com.example.app.ProgressWidget` -> `group.com.example.app`.
    public static func derivedGroup(fromBundleIdentifier id: String) -> String {
        var parts = id.split(separator: ".").map(String.init)
        if let last = parts.last, extensionSuffixes.contains(last), parts.count > 1 { parts.removeLast() }
        return "group." + parts.joined(separator: ".")
    }

    /// Reads `Entitlements / com.apple.security.application-groups` from an `embedded.mobileprovision`
    /// (a CMS container with an XML property list inside). Returns [] for anything unreadable.
    public static func groups(inProvisioningProfile data: Data) -> [String] {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), options: .backwards),
              start.lowerBound < end.upperBound else { return [] }
        let plist = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let root = object as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else { return [] }
        return groups
    }
}
