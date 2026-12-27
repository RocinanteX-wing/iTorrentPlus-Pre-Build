import XCTest
import DownloadSupport
@testable import HttpDownloadCore

/// A crash while the parts were being joined leaves a half-written copy in `Downloads/.incoming`. Nothing reuses it.
final class StaleAssemblyFileTests: ManagerTestCase {
    func testStartRemovesHalfWrittenCopiesAndNothingElse() async throws {
        let incoming = downloads.appendingPathComponent(".incoming")
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
        let stale = incoming.appendingPathComponent("\(UUID().uuidString).assembling")
        let unrelated = incoming.appendingPathComponent("note.txt")
        let finished = downloads.appendingPathComponent("movie.mkv")
        for file in [stale, unrelated, finished] { try Data("x".utf8).write(to: file) }

        let m = makeManager(FakeTransport(server: FakeServer(size: 16)))
        await m.start()

        XCTAssertFalse(fm.fileExists(atPath: stale.path), "the half-written copy is deleted")
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
        XCTAssertTrue(fm.fileExists(atPath: finished.path))
    }
}
