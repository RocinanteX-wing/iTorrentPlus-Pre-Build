import XCTest
import DownloadSupport
@testable import HttpDownloadCore

/// Finished downloads must keep their size after the app is relaunched (they showed "0 B of 2.86 GB (0.00%)"), and the
/// app notifies exactly once when a download finishes.
final class CompletedDownloadTests: XCTestCase {
    private func chunks(received: Int64) -> [ChunkState] {
        (0..<4).map { i in
            ChunkState(index: i, start: Int64(i) * 100, end: Int64(i) * 100 + 99, phase: .done, attempts: 0, bytesReceived: received)
        }
    }

    private func record(_ status: UnifiedStatus, chunks: [ChunkState] = []) -> HttpDownloadRecord {
        var r = HttpDownloadRecord(originalURL: URL(string: "https://e.com/f")!, filename: "f", connectionCount: 4)
        r.status = status; r.totalBytes = 400; r.acceptsRanges = true; r.chunks = chunks
        return r
    }

    // MARK: relaunch

    func testRecoveryLeavesAFinishedDownloadAlone() {
        let finished = record(.completed, chunks: chunks(received: 100))
        // part files are gone after completion, exactly as on a real device
        let report = RecoveryPlanner.reconcile(records: [finished], liveChunks: [], partLength: { _, _ in nil }, autoResume: true)
        let after = report.records[0]
        XCTAssertEqual(after.status, .completed)
        XCTAssertEqual(after.chunks.map(\.phase), [.done, .done, .done, .done])
        XCTAssertEqual(after.downloadedBytes, 400)
        XCTAssertEqual(after.fractionCompleted, 1)
        XCTAssertEqual(report.actions[finished.id], RecoveryAction.none)
    }

    func testPausedDownloadsStillGetTheirBookkeepingRepaired() {
        let paused = record(.paused, chunks: chunks(received: 100))
        let report = RecoveryPlanner.reconcile(records: [paused], liveChunks: [], partLength: { _, _ in nil }, autoResume: true)
        XCTAssertEqual(report.records[0].chunks.map(\.phase), [.pending, .pending, .pending, .pending])
    }

    // MARK: size accessors

    func testAFinishedDownloadReportsItsFullSizeWhateverTheChunksSay() {
        var zeroed = record(.completed, chunks: chunks(received: 0))
        for i in zeroed.chunks.indices { zeroed.chunks[i].phase = .pending }      // what the old recovery produced
        XCTAssertEqual(zeroed.downloadedBytes, 400)
        XCTAssertEqual(zeroed.fractionCompleted, 1)
        XCTAssertEqual(record(.completed, chunks: []).downloadedBytes, 400)
    }

    func testUnfinishedDownloadsStillCountTheirChunks() {
        var r = record(.downloading, chunks: chunks(received: 100))
        r.chunks[3].phase = .pending; r.chunks[3].bytesReceived = 0
        XCTAssertEqual(r.downloadedBytes, 300)
        XCTAssertEqual(r.fractionCompleted ?? 0, 0.75, accuracy: 1e-9)
        var unknownSize = record(.completed); unknownSize.totalBytes = nil
        XCTAssertEqual(unknownSize.fractionCompleted, 1, "unknown size, but finished")
    }

    // MARK: notifications

    func testNotifiesOnlyWhenAKnownDownloadBecomesFinished() {
        let running = record(.downloading), done = { () -> HttpDownloadRecord in var r = running; r.status = .completed; return r }()
        let before = HttpCompletionDetector.statuses(of: [running])
        XCTAssertEqual(HttpCompletionDetector.newlyCompleted(previous: before, records: [done]).map(\.id), [running.id])
        // already finished the last time: no second notification
        XCTAssertEqual(HttpCompletionDetector.newlyCompleted(previous: HttpCompletionDetector.statuses(of: [done]), records: [done]).count, 0)
    }

    func testNeverNotifiesForDownloadsSeenForTheFirstTime() {
        // the queue is loaded at launch with downloads that finished long ago
        let old = record(.completed, chunks: chunks(received: 100))
        XCTAssertEqual(HttpCompletionDetector.newlyCompleted(previous: [:], records: [old]).count, 0)
    }

    func testOtherTransitionsDoNotNotify() {
        for to in UnifiedStatus.allCases where to != .completed {
            var r = record(.downloading); let before = HttpCompletionDetector.statuses(of: [r]); r.status = to
            XCTAssertEqual(HttpCompletionDetector.newlyCompleted(previous: before, records: [r]).count, 0, "\(to)")
        }
    }

    func testSeveralDownloadsFinishingTogether() {
        var a = record(.downloading), b = record(.downloading), c = record(.paused)
        let before = HttpCompletionDetector.statuses(of: [a, b, c])
        a.status = .completed; b.status = .completed
        XCTAssertEqual(Set(HttpCompletionDetector.newlyCompleted(previous: before, records: [a, b, c]).map(\.id)), [a.id, b.id])
    }
}
