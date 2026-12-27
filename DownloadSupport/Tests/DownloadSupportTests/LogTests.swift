import XCTest
@testable import DownloadSupport

final class LogStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testLinesSurviveARestartInOrder() {
        LogStore(directory: directory).write(.info, .app, "first")
        LogStore(directory: directory).write(.error, .http, "second [with] brackets")
        let entries = LogStore(directory: directory).entries()
        XCTAssertEqual(entries.map(\.message), ["first", "second [with] brackets"])
        XCTAssertEqual(entries.map(\.level), [.info, .error])
        XCTAssertEqual(entries.map(\.category), [.app, .http])
        XCTAssertEqual(entries.map(\.id), [0, 1])
        XCTAssertEqual(entries[0].time.count, 23)
    }

    func testAMessageOfSeveralLinesStaysOneEntry() {
        let store = LogStore(directory: directory)
        store.write(.error, .app, "crash\n  at a\n\n2026-01-01 00:00:00.000 [Info] [App] not an entry")
        store.write(.debug, .torrent, "after")
        let entries = store.entries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].message, "crash\n  at a\n\n2026-01-01 00:00:00.000 [Info] [App] not an entry")
    }

    func testSizeIsBoundedAndTheNewestLinesAreKept() {
        let store = LogStore(directory: directory, maxFileBytes: 2_000)
        for i in 0..<500 { store.write(.info, .app, "line \(i)") }
        let entries = store.entries()
        XCTAssertEqual(entries.last?.message, "line 499")
        XCTAssertLessThan(entries.count, 100)
        XCTAssertGreaterThan(entries.count, 30)
        XCTAssertLessThanOrEqual(Data(store.rawText().utf8).count, 4_000)
        XCTAssertEqual(entries.map(\.message), (500 - entries.count..<500).map { "line \($0)" })
    }

    func testClearRemovesEverything() {
        let store = LogStore(directory: directory, maxFileBytes: 200)
        for i in 0..<20 { store.write(.info, .app, "line \(i)") }
        store.clear()
        XCTAssertTrue(store.entries().isEmpty)
        store.write(.info, .app, "again")
        XCTAssertEqual(store.entries().map(\.message), ["again"])
    }

    func testSecretsAreRemovedBeforeWriting() {
        let store = LogStore(directory: directory)
        store.write(.info, .http, "GET https://user:pw@host.example/dl/SECRETTOKEN?key=SECRETKEY")
        XCTAssertFalse(store.rawText().contains("SECRET"))
        XCTAssertFalse(store.rawText().contains("pw@"))
    }

    func testFilters() {
        let entries = [
            LogEntry(id: 0, time: "t", level: .info, category: .app, message: "Launched"),
            LogEntry(id: 1, time: "t", level: .error, category: .http, message: "movie.mkv failed"),
            LogEntry(id: 2, time: "t", level: .error, category: .torrent, message: "disk full"),
        ]
        XCTAssertEqual(LogFilter().apply(entries).count, 3)
        XCTAssertEqual(LogFilter(level: .error).apply(entries).map(\.id), [1, 2])
        XCTAssertEqual(LogFilter(level: .error, category: .http).apply(entries).map(\.id), [1])
        XCTAssertEqual(LogFilter(text: " MOVIE ").apply(entries).map(\.id), [1])
    }
}

final class LogSanitizerTests: XCTestCase {
    func testWebAddressesKeepOnlyHostAndExtension() {
        XCTAssertEqual(LogSanitizer.scrub("from https://cdn.example.com:8443/a/b/TOKEN123/movie.mkv?sig=abc."),
                       "from https://cdn.example.com:8443/….mkv.")
        XCTAssertEqual(LogSanitizer.scrub("https://video-downloads.example.com/ADGPM2abcdefgh"), "https://video-downloads.example.com/…")
        XCTAssertEqual(LogSanitizer.scrub("udp://tracker.example:6969/PASSKEY/announce, then"), "udp://tracker.example:6969/…, then")
        XCTAssertEqual(LogSanitizer.scrub("open http://192.168.1.5"), "open http://192.168.1.5")
        XCTAssertEqual(LogSanitizer.scrub("(https://e.example/x.eyJhbGciOiJIUzI1NiJ9)"), "(https://e.example/…)")
    }

    func testMagnetLinksAndHeadersAreRemoved() {
        XCTAssertEqual(LogSanitizer.scrub("added magnet:?xt=urn:btih:0123&tr=udp%3A%2F%2Ft"), "added magnet:…")
        XCTAssertEqual(LogSanitizer.scrub("Authorization: Bearer abc.def"), "Authorization: <redacted>")
        XCTAssertEqual(LogSanitizer.scrub("sent Cookie=session=42; id=7\nnext"), "sent Cookie: <redacted>\nnext")
    }

    func testOrdinaryTextIsUntouched() {
        let text = "Ranma 1-2 (2024) S03E01.mkv: downloading -> completed, 135800000 bytes in 42 s"
        XCTAssertEqual(LogSanitizer.scrub(text), text)
    }
}

final class SessionJournalTests: XCTestCase {
    private var file: URL!

    override func setUpWithError() throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("journal-\(UUID().uuidString)/session.json")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    private func nextLaunch() -> PreviousSession {
        SessionJournal(fileURL: file).begin(version: "2", inForeground: true)
    }

    func testFirstLaunchHasNothingToReport() {
        XCTAssertEqual(nextLaunch(), PreviousSession.none)
        XCTAssertNil(SessionJournal.report(.none))
    }

    func testNormalEnd() {
        let journal = SessionJournal(fileURL: file)
        _ = journal.begin(version: "1", inForeground: true)
        journal.update { $0.endedNormally = true }
        XCTAssertEqual(nextLaunch(), .endedNormally)
    }

    func testEndWhileOpenIsAnErrorAndCarriesTheMemory() throws {
        let journal = SessionJournal(fileURL: file)
        _ = journal.begin(version: "1", inForeground: true)
        journal.recordMemory(900 << 20)
        journal.recordMemory(400 << 20)
        journal.update { $0.memoryWarnings += 1 }
        let report = try XCTUnwrap(SessionJournal.report(nextLaunch()))
        XCTAssertEqual(report.level, .error)
        XCTAssertTrue(report.message.contains("memory 400 MB, peak 900 MB, 1 memory warnings"), report.message)
    }

    func testBackgroundEndDependsOnTheKeepAlive() throws {
        var journal = SessionJournal(fileURL: file)
        _ = journal.begin(version: "1", inForeground: false)
        XCTAssertEqual(SessionJournal.report(nextLaunch())?.level, .info)

        journal = SessionJournal(fileURL: file)
        _ = journal.begin(version: "1", inForeground: true)
        journal.update { $0.inForeground = false; $0.keptAlive = true }
        XCTAssertEqual(SessionJournal.report(nextLaunch())?.level, .warning)
    }

    func testAnUnreadableFileIsIgnored() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("nonsense".utf8).write(to: file)
        XCTAssertEqual(nextLaunch(), PreviousSession.none)
    }
}

final class MemoryStepTests: XCTestCase {
    func testEachNewStepIsReportedOnceAndAgainAfterAFall() {
        var detector = MemoryStepDetector(step: 100)
        XCTAssertEqual([50, 120, 180, 210, 190, 205, 90, 130].map { detector.shouldReport(Int64($0)) },
                       [false, true, false, true, false, false, false, true])
    }

    func testModelIdentifierIsReadable() {
        XCTAssertFalse(SystemProbe.modelIdentifier.isEmpty)
        XCTAssertEqual(SystemProbe.megabytes(5 << 20), "5 MB")
    }
}
