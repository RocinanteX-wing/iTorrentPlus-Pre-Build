import XCTest
import DownloadSupport
@testable import HttpDownloadCore

/// Remembers what the closures given to `LinkIntake.process` were asked to do (they run on any thread).
final class IntakeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var probedURLs: [URL] = []
    private var addedList: [URL] = []
    private var running = 0
    private var highWater = 0

    func probeStarted(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        probedURLs.append(url); running += 1; highWater = max(highWater, running)
    }
    func probeEnded() { lock.lock(); running -= 1; lock.unlock() }
    func added(_ url: URL) { lock.lock(); addedList.append(url); lock.unlock() }

    var probed: [URL] { lock.lock(); defer { lock.unlock() }; return probedURLs }
    var addedURLs: [URL] { lock.lock(); defer { lock.unlock() }; return addedList }
    var maxParallel: Int { lock.lock(); defer { lock.unlock() }; return highWater }
}

final class LinkIntakeTests: XCTestCase {
    private func process(_ text: String, parallel: Int = 4, recorder: IntakeRecorder = IntakeRecorder(),
                         outcome: @escaping @Sendable (URL) -> LinkProbeOutcome = { _ in .notTorrent },
                         addError: @escaping @Sendable (URL) -> Error? = { _ in nil }) async -> LinkIntakeReport {
        await LinkIntake.process(
            text: text, maxParallelProbes: parallel,
            probe: { url in recorder.probeStarted(url); defer { recorder.probeEnded() }; return outcome(url) },
            add: { url in
                if let error = addError(url) { throw error }
                recorder.added(url)
                return UUID()
            })
    }

    func testSortsAMixedBatchAndOnlyProbesTheAmbiguousLinks() async {
        let recorder = IntakeRecorder()
        let text = """
        magnet:?xt=urn:btih:abc
        https://t.example/a.torrent
        https://f.example/file.zip
        https://t.example/get?id=5
        ftp://f.example/x
        nonsense
        https://f.example/other.bin
        """
        let report = await process(text, recorder: recorder, outcome: { $0.path == "/get" ? .torrent : .notTorrent })

        XCTAssertEqual(report.totalLinks, 7)
        XCTAssertEqual(report.magnets, ["magnet:?xt=urn:btih:abc"])
        XCTAssertEqual(report.torrentURLs.map(\.absoluteString), ["https://t.example/a.torrent", "https://t.example/get?id=5"])
        XCTAssertEqual(report.added.count, 2)
        XCTAssertEqual(recorder.addedURLs.map(\.absoluteString), ["https://f.example/file.zip", "https://f.example/other.bin"])
        XCTAssertEqual(Set(recorder.probed.map(\.absoluteString)),
                       ["https://f.example/file.zip", "https://t.example/get?id=5", "https://f.example/other.bin"])
        XCTAssertEqual(report.failures.map(\.reason), [.unsupportedScheme, .invalid])
        XCTAssertEqual(report.failures.map(\.link), ["ftp://f.example/x", "nonsense"])
        XCTAssertFalse(report.wasCancelled)
        XCTAssertEqual(report.torrentLinkCount, 3)
    }

    func testALinkThatCannotBeProbedIsStillQueuedAsADownload() async {
        let recorder = IntakeRecorder()
        let report = await process("https://f.example/file.zip", recorder: recorder, outcome: { _ in .unknown })
        XCTAssertEqual(report.added.count, 1)
        XCTAssertEqual(recorder.addedURLs.count, 1)
        XCTAssertTrue(report.failures.isEmpty)
    }

    func testEngineErrorsBecomeReadableOutcomes() async {
        let text = """
        https://h.example/dup
        https://h.example/plain
        https://h.example/bad
        https://h.example/gone
        https://h.example/odd
        https://h.example/state
        https://h.example/fine
        """
        let report = await process(text, addError: { url in
            switch url.lastPathComponent {
            case "dup": return HttpDownloadError.duplicate(existing: UUID())
            case "plain": return HttpDownloadError.insecureNotAllowed
            case "bad": return HttpDownloadError.unsupportedURL
            case "gone": return LinkIntakeError.engineUnavailable
            case "state": return HttpDownloadError.invalidState("x")
            case "odd": return NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Boom at https://h.example/p?token=SECRET"])
            default: return nil
            }
        })

        XCTAssertEqual(report.added.count, 1)
        XCTAssertEqual(report.alreadyQueued, ["https://h.example/dup"])
        XCTAssertEqual(report.failures.count, 5)
        XCTAssertEqual(report.failures[0].reason, .plainHTTPDisabled)
        XCTAssertEqual(report.failures[1].reason, .invalid)
        XCTAssertEqual(report.failures[2].reason, .engineUnavailable)
        if case .other(let text) = report.failures[3].reason {
            XCTAssertFalse(text.contains("SECRET"))
        } else { XCTFail("expected .other for the unknown error") }
        XCTAssertEqual(report.failures[4].reason, .other("could not be added"))
    }

    func testDownloadsAreQueuedInTheOrderTheLinksWereWrittenEvenIfProbesFinishInAnotherOrder() async {
        let recorder = IntakeRecorder()
        let text = (1...5).map { "https://f.example/\($0)" }.joined(separator: "\n")
        let report = await LinkIntake.process(
            text: text, maxParallelProbes: 5,
            probe: { url in
                let n = Int(url.lastPathComponent) ?? 0
                try? await Task.sleep(nanoseconds: UInt64(6 - n) * 15_000_000)     // link 1 answers last
                return .notTorrent
            },
            add: { url in recorder.added(url); return UUID() })
        XCTAssertEqual(report.added.count, 5)
        XCTAssertEqual(recorder.addedURLs.map(\.lastPathComponent), ["1", "2", "3", "4", "5"])
    }

    func testNeverProbesMoreLinksAtOnceThanAllowed() async {
        let recorder = IntakeRecorder()
        let text = (1...6).map { "https://f.example/\($0)" }.joined(separator: " ")
        let report = await LinkIntake.process(
            text: text, maxParallelProbes: 2,
            probe: { url in
                recorder.probeStarted(url); defer { recorder.probeEnded() }
                try? await Task.sleep(nanoseconds: 20_000_000)
                return .notTorrent
            },
            add: { url in recorder.added(url); return UUID() })
        XCTAssertEqual(report.added.count, 6)
        XCTAssertEqual(recorder.probed.count, 6)
        XCTAssertLessThanOrEqual(recorder.maxParallel, 2)
    }

    func testCancellingWhileLinksAreBeingCheckedAddsNothing() async {
        let gate = TestGate()
        let recorder = IntakeRecorder()
        let task = Task {
            await LinkIntake.process(
                text: "https://f.example/a.zip https://f.example/b.zip",
                probe: { url in recorder.probeStarted(url); await gate.wait(); recorder.probeEnded(); return .notTorrent },
                add: { url in recorder.added(url); return UUID() })
        }
        var started = false
        for _ in 0..<500 where !started {
            if recorder.probed.count == 2 { started = true } else { try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        XCTAssertTrue(started)
        task.cancel()
        await gate.release()
        let report = await task.value
        XCTAssertTrue(report.wasCancelled)
        XCTAssertTrue(report.added.isEmpty)
        XCTAssertTrue(recorder.addedURLs.isEmpty)
    }

    func testEmptyTextHasNoLinks() async {
        let report = await process("  \n ")
        XCTAssertEqual(report.totalLinks, 0)
        XCTAssertEqual(report.summaryMessage(), "No links found in the text.")
    }

    // MARK: summary text

    func testNoMessageWhenEverythingWorked() async {
        let report = await process("https://f.example/a.zip https://f.example/b.zip")
        XCTAssertEqual(report.added.count, 2)
        XCTAssertNil(report.summaryMessage())
    }

    func testMessageMentionsWhatWasAddedAndWhatWasNot() async {
        let report = await process("https://f.example/a.zip https://f.example/dup nonsense", addError: { url in
            url.lastPathComponent == "dup" ? HttpDownloadError.duplicate(existing: UUID()) : nil
        })
        let message = report.summaryMessage()
        XCTAssertEqual(message, """
        Added 1 download.
        nonsense - not a valid link
        Already in the list: https://f.example/dup
        """)
    }

    func testMessageExplainsSkippedTorrentLinksAndShortensLongLists() async {
        let junk = (1...8).map { "x\($0)" }.joined(separator: " ")
        let report = await process(junk)
        let message = report.summaryMessage(skippedTorrentLinks: 2, maxListed: 3) ?? ""
        XCTAssertTrue(message.contains("x1 - not a valid link"))
        XCTAssertTrue(message.contains("x3 - not a valid link"))
        XCTAssertFalse(message.contains("x4 - not a valid link"))
        XCTAssertTrue(message.contains("5 more links"))
        XCTAssertTrue(message.contains("2 torrent links were not added."))
        XCTAssertFalse(message.hasPrefix("Added"))
        XCTAssertTrue((LinkIntakeReport().summaryMessage(skippedTorrentLinks: 1) ?? "").contains("No links found"))
    }

    // MARK: safe display

    func testDisplayTextHidesQueriesAndOpaqueSegments() {
        let shown = LinkIntake.displayText(for: "https://h.example/files/report.pdf?token=SECRET&sig=ABC")
        XCTAssertTrue(shown.hasPrefix("https://h.example/files/report.pdf"))
        XCTAssertFalse(shown.contains("SECRET"))
        XCTAssertFalse(shown.contains("sig"))
        XCTAssertEqual(LinkIntake.displayText(for: "short"), "short")
        XCTAssertEqual(LinkIntake.displayText(for: String(repeating: "a", count: 60)), String(repeating: "a", count: 48) + "...")
    }
}
