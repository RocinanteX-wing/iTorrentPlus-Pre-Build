import XCTest
@testable import HttpDownloadCore

final class EnvironmentTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("env-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testLayoutMatchesTheDocumentedPaths() {
        let env = HttpDownloadEnvironment(applicationSupport: root.appendingPathComponent("Library/Application Support"),
                                          documents: root.appendingPathComponent("Documents"))
        XCTAssertTrue(env.stateDirectory.path.hasSuffix("Library/Application Support/HttpDownloads"))
        XCTAssertTrue(env.downloadsDirectory.path.hasSuffix("Documents/Downloads"))          // D7: Documents/Downloads
        XCTAssertTrue(env.partsDirectory.path.hasSuffix("HttpDownloads/Parts"))
    }
    func testPrepareCreatesFoldersAndIsRepeatable() throws {
        let env = HttpDownloadEnvironment(applicationSupport: root.appendingPathComponent("s"), documents: root.appendingPathComponent("d"))
        try env.prepare(); try env.prepare()
        var isDir: ObjCBool = false
        for url in [env.stateDirectory, env.partsDirectory, env.downloadsDirectory] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue, url.path)
        }
    }
    func testPersistenceUsesTheStateDirectory() throws {
        let env = HttpDownloadEnvironment(applicationSupport: root.appendingPathComponent("s"), documents: root.appendingPathComponent("d"))
        let pm = env.makePersistence()
        XCTAssertEqual(pm.rootDirectory, env.stateDirectory)
        XCTAssertEqual(pm.partsRoot, env.partsDirectory)
    }
    func testStandardEnvironmentIsUsable() throws {
        let env = try HttpDownloadEnvironment.standard()
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.downloadsDirectory.path))
        XCTAssertEqual(env.downloadsDirectory.lastPathComponent, "Downloads")
    }
}
