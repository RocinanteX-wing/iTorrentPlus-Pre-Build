import XCTest
import DownloadSupport
@testable import HttpDownloadCore

final class RangeValidationTests: XCTestCase {
    let v = Validators(etag: "\"v1\"", lastModified: "Mon, 01 Jan 2024 00:00:00 GMT")
    func exp(_ lo: Int64 = 100, _ hi: Int64 = 199, total: Int64? = 1000) -> RangeExpectation { RangeExpectation(range: lo...hi, knownTotal: total, validators: v) }
    func r(_ code: Int, _ h: [String: String] = [:]) -> HTTPResponseInfo { HTTPResponseInfo(statusCode: code, headers: h) }

    func testAcceptedExactRange() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes 100-199/1000", "Content-Length": "100", "ETag": "\"v1\""]), expecting: exp()), .accepted)
    }
    func testAcceptedWhenServerSendsNoValidatorsAndStarTotal() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes 100-199/*"]), expecting: exp()), .accepted)
    }
    func testMissingAndMalformedContentRange() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206), expecting: exp()), .rangeMismatch("missing Content-Range"))
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206, ["Content-Range": "garbage"]), expecting: exp()), .rangeMismatch("invalid Content-Range"))
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes */1000"]), expecting: exp()), .rangeMismatch("invalid Content-Range"))
    }
    func testWrongRangeIsRejectedNeverAssembled() {
        for header in ["bytes 0-99/1000", "bytes 100-150/1000", "bytes 101-199/1000", "bytes 100-250/1000"] {
            guard case .rangeMismatch = RangeResponseValidator.verdict(for: r(206, ["Content-Range": header]), expecting: exp()) else { return XCTFail(header) }
        }
    }
    func testDifferentTotalMeansFileChanged() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes 100-199/2000"]), expecting: exp()), .fileChanged)
    }
    func testChangedEtagOn206MeansFileChanged() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes 100-199/1000", "ETag": "\"v2\""]), expecting: exp()), .fileChanged)
    }
    func testContentLengthMustMatchRange() {
        guard case .rangeMismatch = RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes 100-199/1000", "Content-Length": "99"]), expecting: exp()) else { return XCTFail() }
    }
    func testContentCodedRangeResponseIsRejected() {
        guard case .rangeMismatch = RangeResponseValidator.verdict(for: r(206, ["Content-Range": "bytes 100-199/1000", "Content-Encoding": "gzip"]), expecting: exp()) else { return XCTFail() }
    }
    func test200IsRangeIgnoredOrFileChanged() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(200, ["ETag": "\"v1\""]), expecting: exp()), .rangeIgnored)
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(200), expecting: exp()), .rangeIgnored)
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(200, ["ETag": "\"v9\""]), expecting: exp()), .fileChanged)
    }
    func testStatusClasses() {
        XCTAssertEqual(RangeResponseValidator.verdict(for: r(416), expecting: exp()), .unsatisfiable)
        for c in [401, 403, 404, 410] { XCTAssertEqual(RangeResponseValidator.verdict(for: r(c), expecting: exp()), .accessDenied(c)) }
        for c in [408, 425, 429, 500, 502, 503, 504] { XCTAssertEqual(RangeResponseValidator.verdict(for: r(c), expecting: exp()), .retryable(c)) }
        for c in [301, 302, 400, 405] { XCTAssertEqual(RangeResponseValidator.verdict(for: r(c), expecting: exp()), .failed(c)) }
    }
    func testFullResponse() {
        XCTAssertEqual(RangeResponseValidator.verdictForFullResponse(r(200, ["Content-Length": "1000"]), expectedTotal: 1000, validators: v), .accepted)
        XCTAssertEqual(RangeResponseValidator.verdictForFullResponse(r(200, ["Content-Length": "999"]), expectedTotal: 1000, validators: v), .fileChanged)
        XCTAssertEqual(RangeResponseValidator.verdictForFullResponse(r(200, ["ETag": "\"other\""]), expectedTotal: nil, validators: v), .fileChanged)
        XCTAssertEqual(RangeResponseValidator.verdictForFullResponse(r(200, ["Content-Length": "5", "Content-Encoding": "gzip"]), expectedTotal: 1000, validators: Validators()), .accepted)
        guard case .rangeMismatch = RangeResponseValidator.verdictForFullResponse(r(206), expectedTotal: nil, validators: v) else { return XCTFail() }
        XCTAssertEqual(RangeResponseValidator.verdictForFullResponse(r(403), expectedTotal: nil, validators: v), .accessDenied(403))
    }
}

final class ModelTests: XCTestCase {
    let url = URL(string: "https://example.com/f.bin")!

    func testInitClampsConnectionsAndFlagsInsecure() {
        XCTAssertEqual(HttpDownloadRecord(originalURL: url, filename: "f", connectionCount: 99).connectionCount, 16)
        XCTAssertEqual(HttpDownloadRecord(originalURL: url, filename: "f", connectionCount: 0).connectionCount, 1)
        XCTAssertFalse(HttpDownloadRecord(originalURL: url, filename: "f", connectionCount: 4).isInsecure)
        XCTAssertTrue(HttpDownloadRecord(originalURL: URL(string: "http://example.com/f")!, filename: "f", connectionCount: 4).isInsecure)
    }
    func testDownloadedBytesAndFraction() {
        var r = HttpDownloadRecord(originalURL: url, filename: "f", connectionCount: 4)
        r.totalBytes = 400
        r.chunks = [ChunkState(index: 0, start: 0, end: 99, phase: .done),
                    ChunkState(index: 1, start: 100, end: 199, phase: .inFlight, bytesReceived: 40),
                    ChunkState(index: 2, start: 200, end: 299),
                    ChunkState(index: 3, start: 300, end: 399, phase: .inFlight, bytesReceived: 5000)]  // bogus overshoot is clamped
        XCTAssertEqual(r.downloadedBytes, 100 + 40 + 100)
        XCTAssertEqual(r.fractionCompleted!, 240.0 / 400.0, accuracy: 1e-9)
        XCTAssertEqual(r.chunksDone, 1); XCTAssertEqual(r.chunksInFlight, 2); XCTAssertFalse(r.allChunksDone)
    }
    func testOpenEndedChunkCountsReceivedBytes() {
        var r = HttpDownloadRecord(originalURL: url, filename: "f", connectionCount: 1)
        r.chunks = [ChunkState(index: 0, start: 0, end: -1, phase: .inFlight, bytesReceived: 777)]
        XCTAssertEqual(r.downloadedBytes, 777); XCTAssertNil(r.fractionCompleted)
    }
    func testCodableRoundTrip() throws {
        var r = HttpDownloadRecord(originalURL: url, filename: "f.bin", connectionCount: 6, requestHeaders: ["Accept": "*/*"])
        r.status = .needsAttention; r.attention = .fileChanged
        r.validators = Validators(etag: "\"x\""); r.chunks = ChunkPlanner.plan(totalBytes: 50 << 20, acceptsRanges: true, connections: 6)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(HttpDownloadRecord.self, from: try enc.encode(r))
        XCTAssertEqual(back.id, r.id); XCTAssertEqual(back.attention, .fileChanged); XCTAssertEqual(back.chunks, r.chunks)
        XCTAssertEqual(back.validators, r.validators); XCTAssertEqual(back.connectionCount, 6)
    }
    func testURLKeyNormalisation() {
        func k(_ s: String) -> String? { URLKey.key(for: URL(string: s)!) }
        XCTAssertEqual(k("HTTPS://Example.COM:443/a/b?x=1#frag"), "https://example.com/a/b?x=1")
        XCTAssertEqual(k("http://example.com:80"), "http://example.com/")
        XCTAssertEqual(k("http://example.com:8080/a"), "http://example.com:8080/a")
        XCTAssertEqual(k("https://example.com/a?"), "https://example.com/a")
        XCTAssertNotEqual(k("https://example.com/a?x=1"), k("https://example.com/a?x=2"))
        XCTAssertNotEqual(k("http://example.com/a"), k("https://example.com/a"))
        XCTAssertNil(k("ftp://example.com/a")); XCTAssertNil(k("magnet:?xt=urn:btih:abc"))
    }
    func testSettingsAreClamped() {
        let s = HttpDownloadSettings(defaultConnections: 50, maxSimultaneousDownloads: 0)
        XCTAssertEqual(s.defaultConnections, 16); XCTAssertEqual(s.maxSimultaneousDownloads, 1)
        XCTAssertEqual(HttpDownloadSettings.default.defaultConnections, 4)
    }
}

final class StatisticsTests: XCTestCase {
    func testSnapshotNumbers() {
        var r = HttpDownloadRecord(originalURL: URL(string: "https://e.com/f")!, filename: "f", connectionCount: 8)
        r.totalBytes = 10_000; r.retryCount = 3
        r.chunks = [ChunkState(index: 0, start: 0, end: 4999, phase: .done), ChunkState(index: 1, start: 5000, end: 9999, phase: .inFlight, bytesReceived: 1000)]
        var t = StatisticsTracker()
        t.update(downloadedBytes: 0, at: 0)
        t.update(downloadedBytes: 6000, at: 6)
        let s = t.snapshot(for: r, activeConnections: 1, now: 6)
        XCTAssertEqual(s.downloadedBytes, 6000); XCTAssertEqual(s.currentSpeed, 1000, accuracy: 1e-6)
        XCTAssertEqual(s.averageSpeed, 1000, accuracy: 1e-6); XCTAssertEqual(s.eta!, 4, accuracy: 1e-6)
        XCTAssertEqual(s.activeConnections, 1); XCTAssertEqual(s.configuredConnections, 8)
        XCTAssertEqual(s.retryCount, 3); XCTAssertEqual(s.chunksTotal, 2); XCTAssertEqual(s.chunksDone, 1); XCTAssertEqual(s.chunksInFlight, 1)
        XCTAssertEqual(s.fraction!, 0.6, accuracy: 1e-9)
    }
    func testUnknownTotalHasNoEtaOrFraction() {
        var r = HttpDownloadRecord(originalURL: URL(string: "https://e.com/f")!, filename: "f", connectionCount: 1)
        r.chunks = [ChunkState(index: 0, start: 0, end: -1, phase: .inFlight, bytesReceived: 500)]
        var t = StatisticsTracker(); t.update(downloadedBytes: 0, at: 0); t.update(downloadedBytes: 500, at: 1)
        let s = t.snapshot(for: r, activeConnections: 1, now: 1)
        XCTAssertNil(s.eta); XCTAssertNil(s.fraction)
    }
    func testManagerKeepsIndependentTrackers() {
        let m = DownloadStatisticsManager()
        let a = UUID(), b = UUID()
        m.update(id: a, downloadedBytes: 0, at: 0); m.update(id: a, downloadedBytes: 100, at: 1)
        m.update(id: b, downloadedBytes: 0, at: 0); m.update(id: b, downloadedBytes: 900, at: 1)
        var ra = HttpDownloadRecord(id: a, originalURL: URL(string: "https://e.com/a")!, filename: "a", connectionCount: 4)
        ra.chunks = [ChunkState(index: 0, start: 0, end: 999, phase: .inFlight, bytesReceived: 100)]
        XCTAssertEqual(m.snapshot(for: ra, activeConnections: 1, now: 1).currentSpeed, 100, accuracy: 1e-6)
        m.remove(id: a)
        XCTAssertEqual(m.snapshot(for: ra, activeConnections: 0, now: 1).currentSpeed, 0)
    }
}

final class PersistenceTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws { root = FileManager.default.temporaryDirectory.appendingPathComponent("pm-\(UUID().uuidString)") }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testSaveLoadAndSensitiveHeadersNeverReachDisk() throws {
        let pm = DownloadPersistenceManager(rootDirectory: root)
        XCTAssertEqual(try pm.load(), [])
        var r = HttpDownloadRecord(originalURL: URL(string: "https://e.com/f")!, filename: "f", connectionCount: 4,
                                   requestHeaders: ["Authorization": "Bearer TOP-SECRET", "Cookie": "sid=SECRET", "Accept": "*/*"])
        r.chunks = ChunkPlanner.plan(totalBytes: 20 << 20, acceptsRanges: true, connections: 4)
        try pm.save([r])
        let raw = try String(contentsOf: root.appendingPathComponent("downloads.json"))
        XCTAssertFalse(raw.contains("TOP-SECRET")); XCTAssertFalse(raw.contains("SECRET"))
        let loaded = try pm.load()
        XCTAssertEqual(loaded.count, 1); XCTAssertEqual(loaded[0].requestHeaders, ["Accept": "*/*"]); XCTAssertEqual(loaded[0].chunks, r.chunks)
        XCTAssertEqual(r.requestHeaders.count, 3)               // the in-memory record keeps them for this session
    }
    func testPartLayoutAndCleanup() throws {
        let pm = DownloadPersistenceManager(rootDirectory: root)
        let id = UUID()
        let p = pm.partURL(for: id, chunk: 7)
        XCTAssertEqual(p.lastPathComponent, "chunk-000007.part")
        XCTAssertTrue(p.path.contains("/Parts/\(id.uuidString)/"))
        XCTAssertNil(pm.partLength(for: id, chunk: 7))
        try FileManager.default.createDirectory(at: pm.partsDirectory(for: id), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 123).write(to: p)
        XCTAssertEqual(pm.partLength(for: id, chunk: 7), 123)
        pm.removeParts(for: id)
        XCTAssertNil(pm.partLength(for: id, chunk: 7))
    }
}

final class RecoveryTests: XCTestCase {
    let url = URL(string: "https://e.com/f")!
    func record(_ status: UnifiedStatus, chunks: [ChunkState]) -> HttpDownloadRecord {
        var r = HttpDownloadRecord(originalURL: url, filename: "f", connectionCount: 4)
        r.status = status; r.totalBytes = 400; r.acceptsRanges = true; r.chunks = chunks
        return r
    }
    func four(_ phases: [ChunkPhase], received: [Int64] = [0, 0, 0, 0]) -> [ChunkState] {
        (0..<4).map { ChunkState(index: $0, start: Int64($0) * 100, end: Int64($0) * 100 + 99, phase: phases[$0], bytesReceived: received[$0]) }
    }
    func run(_ r: HttpDownloadRecord, files: [Int: Int64] = [:], hasFile: Bool = false, auto: Bool = true) -> (HttpDownloadRecord, RecoveryAction) {
        let rep = RecoveryPlanner.reconcile(records: [r], partLength: { _, i in files[i] }, hasFile: { _ in hasFile }, autoResume: auto)
        return (rep.records[0], rep.actions[r.id]!)
    }

    func testDoneChunkWithMissingOrShortFileGoesBackToPending() {
        let (r, a) = run(record(.downloading, chunks: four([.done, .done, .pending, .pending])), files: [0: 100, 1: 60])
        XCTAssertEqual(r.chunks.map(\.phase), [.done, .pending, .pending, .pending])
        XCTAssertEqual(a, .resume); XCTAssertEqual(r.status, .queued)
    }
    func testChunksWrittenIntoTheFileAreTrustedAndUnfinishedOnesAskedForAgain() {
        var item = record(.downloading, chunks: four([.done, .inFlight, .done, .pending], received: [0, 40, 0, 0]))
        item.targetFilename = "f"
        let (r, a) = run(item, hasFile: true)
        XCTAssertEqual(r.chunks.map(\.phase), [.done, .pending, .done, .pending])
        XCTAssertEqual(r.chunks[1].bytesReceived, 0)
        XCTAssertEqual(r.targetFilename, "f")
        XCTAssertEqual(r.status, .queued); XCTAssertEqual(a, .resume)
    }
    func testIfTheFileIsGoneEverythingIsAskedForAgain() {
        for status in [UnifiedStatus.downloading, .paused] {
            var item = record(status, chunks: four([.done, .done, .done, .done]))
            item.targetFilename = "f"
            let (r, _) = run(item, hasFile: false)
            XCTAssertEqual(r.chunks.map(\.phase), [.pending, .pending, .pending, .pending])
            XCTAssertNil(r.targetFilename)
        }
    }
    func testAllChunksInTheFileOnlyNeedsFinishing() {
        var item = record(.downloading, chunks: four([.done, .done, .done, .done]))
        item.targetFilename = "f"
        XCTAssertEqual(run(item, hasFile: true).1, .assemble)
    }
    func testInFlightFinishedWhileAppWasAwayBecomesDone() {
        let (r, _) = run(record(.downloading, chunks: four([.done, .done, .done, .inFlight])), files: [0: 100, 1: 100, 2: 100, 3: 100])
        XCTAssertEqual(r.chunks.map(\.phase), [.done, .done, .done, .done])
        XCTAssertEqual(r.status, .assembling)
    }
    func testAllDoneRequestsAssembly() {
        let (r, a) = run(record(.downloading, chunks: four([.done, .done, .done, .done])), files: [0: 100, 1: 100, 2: 100, 3: 100])
        XCTAssertEqual(a, .assemble); XCTAssertEqual(r.status, .assembling)
    }
    func testInterruptedAssemblyWithAllPartsPresentAssemblesAgain() {
        let (_, a) = run(record(.assembling, chunks: four([.done, .done, .done, .done])), files: [0: 100, 1: 100, 2: 100, 3: 100])
        XCTAssertEqual(a, .assemble)
    }
    func testInterruptedAssemblyWithMissingPartResumesDownloadingThatChunk() {
        let (r, a) = run(record(.assembling, chunks: four([.done, .done, .done, .done])), files: [0: 100, 1: 100, 2: 100])
        XCTAssertEqual(r.chunks.map(\.phase), [.done, .done, .done, .pending]); XCTAssertEqual(a, .resume)
    }
    func testWithoutAutoResumeActiveItemsBecomePaused() {
        let (r, a) = run(record(.downloading, chunks: four([.done, .inFlight, .pending, .pending])), files: [0: 100], auto: false)
        XCTAssertEqual(r.status, .paused); XCTAssertEqual(a, RecoveryAction.none)
        XCTAssertEqual(r.chunks[1].phase, .pending)
    }
    func testItemNeverProbedRestartsOrPauses() {
        XCTAssertEqual(run(record(.probing, chunks: []), auto: true).0.status, .queued)
        XCTAssertEqual(run(record(.probing, chunks: []), auto: false).0.status, .paused)
    }
    func testTerminalAndAttentionItemsAreNotRestarted() {
        for s in [UnifiedStatus.completed, .failed, .needsAttention, .paused] {
            let (r, a) = run(record(s, chunks: four([.done, .pending, .pending, .pending])), files: [0: 100])
            XCTAssertEqual(r.status, s); XCTAssertEqual(a, RecoveryAction.none)
        }
    }
    func testPausedItemStillHasChunkBookkeepingRepaired() {
        let (r, _) = run(record(.paused, chunks: four([.done, .inFlight, .pending, .pending], received: [0, 77, 0, 0])), files: [0: 50])
        XCTAssertEqual(r.chunks.map(\.phase), [.pending, .pending, .pending, .pending])   // chunk 0 file is short
        XCTAssertTrue(r.chunks.allSatisfy { $0.bytesReceived == 0 })
    }
    func testQueuedItemWithChunksIsResumed() {
        XCTAssertEqual(run(record(.queued, chunks: four([.pending, .pending, .pending, .pending]))).1, .resume)
        XCTAssertEqual(run(record(.queued, chunks: [])).1, RecoveryAction.none)
    }
}
