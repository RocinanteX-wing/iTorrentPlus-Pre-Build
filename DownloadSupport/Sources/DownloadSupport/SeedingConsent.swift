import Foundation

/// The torrents the user started again by hand after they had finished. "Stop on download finish" leaves these seeding and
/// stops every other torrent that is found seeding, also after a restart of the app.
public final class SeedingConsent: @unchecked Sendable {
    public static let shared = SeedingConsent()

    private static let key = "torrentsAllowedToSeed"
    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func allows(_ torrent: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stored.contains(torrent)
    }

    public func allow(_ torrent: String) { change { $0.insert(torrent) } }

    public func forget(_ torrent: String) { change { $0.remove(torrent) } }

    private var stored: Set<String> { Set(defaults.stringArray(forKey: Self.key) ?? []) }

    private func change(_ edit: (inout Set<String>) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var value = stored
        edit(&value)
        if value != stored { defaults.set(value.sorted(), forKey: Self.key) }
    }
}
