import XCTest
import DownloadSupport
@testable import HttpDownloadCore

final class LogPlannerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func record(created: TimeInterval = 2_000) -> HttpDownloadRecord {
        HttpDownloadRecord(originalURL: URL(string: "https://f.example/t/data.bin")!, filename: "data.bin", connectionCount: 4,
                           createdAt: Date(timeIntervalSince1970: created))
    }

    func testNewDownloadThenItsStatesAndReasons() {
        var planner = HttpLogPlanner(startedAt: start)
        XCTAssertTrue(planner.events(for: []).isEmpty)

        var r = record()
        XCTAssertEqual(planner.events(for: [r]).map(\.message), ["Added data.bin from https://f.example/t/data.bin"])

        r.status = .downloading
        r.totalBytes = 100
        r.acceptsRanges = true
        let started = planner.events(for: [r])
        XCTAssertEqual(started.map(\.message), ["data.bin: queued -> downloading",
                                               "data.bin: 100 bytes, resumable yes, 0 part(s), up to 4 connection(s)"])
        XCTAssertTrue(planner.events(for: [r]).isEmpty, "nothing changed, nothing to say")

        r.status = .retrying
        r.retryCount = 1
        r.lastError = "timed out"
        let retry = planner.events(for: [r])
        XCTAssertEqual(retry.map(\.level), [.warning])
        XCTAssertEqual(retry.map(\.message), ["data.bin: downloading -> retrying: timed out"])

        r.status = .needsAttention
        r.attention = .insufficientSpace
        XCTAssertEqual(planner.events(for: [r]).map(\.level), [.error])
    }

    func testSavingAndFinishingAskForTheMemoryReading() {
        var planner = HttpLogPlanner(startedAt: start)
        var r = record()
        r.status = .downloading
        _ = planner.events(for: [r])
        r.status = .assembling
        XCTAssertEqual(planner.events(for: [r]).map(\.wantsMemory), [true])
        r.status = .completed
        r.totalBytes = 7
        r.startedAt = Date(timeIntervalSince1970: 2_000)
        r.completedAt = Date(timeIntervalSince1970: 2_042)
        XCTAssertEqual(planner.events(for: [r]).map(\.message), ["data.bin: assembling -> completed, 7 bytes in 42 s"])
    }

    func testTheSavedQueueIsNotReportedAsAddedAndRemovalIsLogged() {
        var planner = HttpLogPlanner(startedAt: start)
        var old = record(created: 10)
        old.status = .paused
        let loaded = planner.events(for: [old])
        XCTAssertEqual(loaded.map(\.message), ["In the queue: data.bin, paused, size unknown"])
        XCTAssertEqual(loaded.map(\.level), [.info])
        XCTAssertEqual(planner.events(for: []).map(\.message), ["Removed data.bin (was paused)"])
        XCTAssertTrue(planner.events(for: []).isEmpty)
    }
}
