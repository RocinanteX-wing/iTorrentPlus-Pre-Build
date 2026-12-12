import XCTest
import DownloadSupport
@testable import HttpDownloadCore

final class DetailsPresentationTests: XCTestCase {
    private func record(_ status: UnifiedStatus = .downloading, chunks: [ChunkState] = [], total: Int64? = nil) -> HttpDownloadRecord {
        var r = HttpDownloadRecord(originalURL: URL(string: "https://f.example/data.bin")!, filename: "data.bin", connectionCount: 4)
        r.status = status
        r.chunks = chunks
        r.totalBytes = total
        return r
    }

    // MARK: status rules

    func testOnlyFailedAndAttentionCanBeRetried() {
        for status in UnifiedStatus.allCases {
            XCTAssertEqual(status.httpCanRetry, status == .failed || status == .needsAttention, "\(status)")
        }
    }

    func testLiveActivityExistsExactlyWhileTheEngineWorks() {
        let expected: [UnifiedStatus: HttpLiveActivityPhase?] = [
            .probing: .fetchingMetadata, .downloading: .downloading, .retrying: .downloading, .assembling: .finishing,
            .queued: nil, .paused: nil, .completed: nil, .failed: nil, .needsAttention: nil,
        ]
        XCTAssertEqual(Set(expected.keys), Set(UnifiedStatus.allCases), "a new status needs a decision")
        for status in UnifiedStatus.allCases { XCTAssertEqual(status.httpLiveActivityPhase, expected[status]!, "\(status)") }
        // consistent with the list: an activity exists exactly for the statuses the list calls "Downloading"
        for status in UnifiedStatus.allCases { XCTAssertEqual(status.httpLiveActivityPhase != nil, status.httpListGroup == .downloading, "\(status)") }
    }

    // MARK: safe numbers

    private func stats(speed: Double, eta: TimeInterval?) -> DownloadStatistics {
        DownloadStatistics(downloadedBytes: 0, totalBytes: 100, currentSpeed: speed, averageSpeed: speed, eta: eta, activeConnections: 1,
                           configuredConnections: 4, retryCount: 0, chunksTotal: 1, chunksDone: 0, chunksInFlight: 1, activeSeconds: 1)
    }

    func testSpeedIsAlwaysAUsableWholeNumber() {
        XCTAssertEqual(stats(speed: 1234.6, eta: nil).displaySpeed, 1235)
        XCTAssertEqual(stats(speed: 0, eta: nil).displaySpeed, 0)
        XCTAssertEqual(stats(speed: -5, eta: nil).displaySpeed, 0)
        XCTAssertEqual(stats(speed: .nan, eta: nil).displaySpeed, 0)
        XCTAssertEqual(stats(speed: .infinity, eta: nil).displaySpeed, 0)
        XCTAssertEqual(stats(speed: 1e30, eta: nil).displaySpeed, UInt64.max)
    }

    func testEtaIsOnlyShownWhenItMeansSomething() {
        XCTAssertEqual(stats(speed: 1, eta: 90.4).displayETA, 90)
        XCTAssertEqual(stats(speed: 1, eta: 0).displayETA, 0)
        XCTAssertNil(stats(speed: 1, eta: nil).displayETA)
        XCTAssertNil(stats(speed: 1, eta: -1).displayETA)
        XCTAssertNil(stats(speed: 1, eta: .nan).displayETA)
        XCTAssertNil(stats(speed: 1, eta: .infinity).displayETA)
        XCTAssertNil(stats(speed: 1, eta: 8_640_000).displayETA, "100 days or more")
        XCTAssertEqual(stats(speed: 1, eta: 8_639_999).displayETA, 8_639_999)
    }

    // MARK: segmented progress

    func testNoChunksShowsTheOverallFraction() {
        var r = record(total: 1_000)
        XCTAssertEqual(r.segmentProgress(), [0])
        r.status = .completed
        XCTAssertEqual(r.segmentProgress(), [1])
    }

    func testChunkProgressIsPerChunk() {
        let r = record(chunks: [
            ChunkState(index: 0, start: 0, end: 99, phase: .done, attempts: 0, bytesReceived: 100),
            ChunkState(index: 1, start: 100, end: 199, phase: .inFlight, attempts: 0, bytesReceived: 25),
            ChunkState(index: 2, start: 200, end: 299, phase: .pending, attempts: 0, bytesReceived: 0),
        ])
        XCTAssertEqual(r.segmentProgress(), [1, 0.25, 0])
    }

    func testOpenEndedChunkHasNoFractionUntilDone() {
        var r = record(chunks: [ChunkState(index: 0, start: 0, end: -1, phase: .inFlight, attempts: 0, bytesReceived: 5_000)])
        XCTAssertEqual(r.segmentProgress(), [0])
        r.chunks[0].phase = .done
        XCTAssertEqual(r.segmentProgress(), [1])
    }

    func testBytesAreClampedToTheChunk() {
        let r = record(chunks: [ChunkState(index: 0, start: 0, end: 99, phase: .inFlight, attempts: 0, bytesReceived: 5_000)])
        XCTAssertEqual(r.segmentProgress(), [1])
    }

    func testLongChunkListsAreAveragedIntoSegments() {
        var chunks: [ChunkState] = []
        for i in 0..<1_000 {
            let start = Int64(i) * 10
            let isDone = i < 500
            chunks.append(ChunkState(index: i, start: start, end: start + 9, phase: isDone ? .done : .pending, attempts: 0, bytesReceived: isDone ? 10 : 0))
        }
        let progress = record(chunks: chunks).segmentProgress(maxSegments: 200)
        XCTAssertEqual(progress.count, 200)
        XCTAssertTrue(progress[..<100].allSatisfy { $0 == 1 })
        XCTAssertTrue(progress[100...].allSatisfy { $0 == 0 })
    }

    func testAveragingIsWeightedAndCoversEveryChunk() {
        // 3 chunks into 2 segments: the first segment is chunk 0, the second averages chunks 1 and 2 by size
        let chunks = [
            ChunkState(index: 0, start: 0, end: 9, phase: .done, attempts: 0, bytesReceived: 10),
            ChunkState(index: 1, start: 10, end: 29, phase: .done, attempts: 0, bytesReceived: 20),    // 20 bytes, full
            ChunkState(index: 2, start: 30, end: 39, phase: .pending, attempts: 0, bytesReceived: 0),  // 10 bytes, empty
        ]
        let progress = record(chunks: chunks).segmentProgress(maxSegments: 2)
        XCTAssertEqual(progress.count, 2)
        XCTAssertEqual(progress[0], 1, accuracy: 1e-9)
        XCTAssertEqual(progress[1], 20.0 / 30.0, accuracy: 1e-9)
    }

    func testSegmentLimitEdgeCases() {
        var chunks: [ChunkState] = []
        for i in 0..<5 {
            let start = Int64(i) * 10
            chunks.append(ChunkState(index: i, start: start, end: start + 9, phase: .done, attempts: 0, bytesReceived: 10))
        }
        XCTAssertEqual(record(chunks: chunks).segmentProgress(maxSegments: 1), [1])
        XCTAssertEqual(record(chunks: chunks).segmentProgress(maxSegments: 0), [1], "a limit below 1 behaves like 1")
        XCTAssertEqual(record(chunks: chunks).segmentProgress(maxSegments: 500).count, 5, "never invents segments")
    }

    // MARK: settings choices

    func testSettingsChoicesStayWithinTheEngineLimits() {
        XCTAssertTrue(HttpSettingsChoices.connectionsPerDownload.allSatisfy { ConnectionLimits.clamp($0) == $0 })
        XCTAssertTrue(HttpSettingsChoices.connectionsPerDownload.contains(ConnectionLimits.default))
        XCTAssertTrue(HttpSettingsChoices.connectionsPerDownload.contains(ConnectionLimits.minimum))
        XCTAssertTrue(HttpSettingsChoices.connectionsPerDownload.contains(ConnectionLimits.maximum))
        XCTAssertTrue(HttpSettingsChoices.simultaneousDownloads.allSatisfy { HttpDownloadSettings(maxSimultaneousDownloads: $0).maxSimultaneousDownloads == $0 })
        XCTAssertTrue(HttpSettingsChoices.simultaneousDownloads.contains(HttpDownloadSettings.default.maxSimultaneousDownloads))
        XCTAssertEqual(HttpSettingsChoices.connectionsPerDownload, HttpSettingsChoices.connectionsPerDownload.sorted())
        XCTAssertEqual(HttpSettingsChoices.simultaneousDownloads, HttpSettingsChoices.simultaneousDownloads.sorted())
    }

    // MARK: Live Activity planning

    func testPlannerStartsUpdatesAndEnds() {
        let active = record(.downloading), another = record(.probing), paused = record(.paused), done = record(.completed), queued = record(.queued)
        let existing: Set<String> = [another.id.uuidString, paused.id.uuidString, done.id.uuidString]
        let plan = HttpLiveActivityPlanner.plan(records: [active, another, paused, done, queued], existing: existing)
        XCTAssertEqual(plan, [.start(active.id), .update(another.id), .end(paused.id.uuidString), .end(done.id.uuidString)])
    }

    func testPlannerEndsActivitiesOfRemovedDownloadsButNeverTouchesTorrents() {
        let gone = UUID()
        let torrentHash = "0123456789abcdef0123456789abcdef01234567"
        let plan = HttpLiveActivityPlanner.plan(records: [], existing: [gone.uuidString, torrentHash])
        XCTAssertEqual(plan, [.end(gone.uuidString)])
    }

    func testPlannerDoesNothingWhenNothingChanges() {
        XCTAssertEqual(HttpLiveActivityPlanner.plan(records: [], existing: []), [])
        let queued = record(.queued), failed = record(.failed)
        XCTAssertEqual(HttpLiveActivityPlanner.plan(records: [queued, failed], existing: []), [])
    }
}
