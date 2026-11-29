import Foundation

/// Where the HTTP engine keeps its files.
///
/// - `stateDirectory` (Application Support/HttpDownloads): the queue file and the chunk files in `Parts/`.
///   Chunks are bulky and recreatable, so `Parts/` is excluded from device backups.
/// - `downloadsDirectory` (Documents/Downloads): finished files, visible in the Files app.
///   Assembly writes into a hidden `.incoming` folder inside it and moves finished files into place.
public struct HttpDownloadEnvironment: Sendable, Equatable {
    public let stateDirectory: URL
    public let downloadsDirectory: URL

    public init(applicationSupport: URL, documents: URL) {
        self.stateDirectory = applicationSupport.appendingPathComponent("HttpDownloads", isDirectory: true)
        self.downloadsDirectory = documents.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// The app's real sandbox locations.
    public static func standard(fileManager: FileManager = .default) throws -> HttpDownloadEnvironment {
        let support = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let docs = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let env = HttpDownloadEnvironment(applicationSupport: support, documents: docs)
        try env.prepare(fileManager: fileManager)
        return env
    }

    public var partsDirectory: URL { stateDirectory.appendingPathComponent("Parts", isDirectory: true) }

    /// Creates the folders (safe to call repeatedly) and excludes `Parts/` from backups.
    public func prepare(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: partsDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var parts = partsDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? parts.setResourceValues(values)
        #endif
    }

    public func makePersistence(fileManager: FileManager = .default) -> DownloadPersistenceManager {
        DownloadPersistenceManager(rootDirectory: stateDirectory, fileManager: fileManager)
    }
}
