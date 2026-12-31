import XCTest
import DownloadSupport
@testable import HttpDownloadCore

/// Records each wait and holds it until the test lets it end.
private final class Waits: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: [TimeInterval] = []
    private var open = false

    var all: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return seconds }
    func release() { lock.lock(); open = true; lock.unlock() }
    private var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }

    func sleep(_ delay: TimeInterval) async {
        lock.lock(); seconds.append(delay); lock.unlock()
        while !isOpen, !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
    }
}

final class BusyServerTests: ManagerTestCase {
    private func manager(_ transport: FakeTransport, connections: Int, waits: Waits) -> HttpDownloadManager {
        HttpDownloadManager(persistence: DownloadPersistenceManager(rootDirectory: store), transport: transport,
                            downloadsDirectory: downloads, settings: settings(connections: connections),
                            spaceGuard: DiskSpaceGuard(provider: FixedSpace(bytes: 1 << 40), minimumHeadroom: 0, headroomFraction: 0),
                            persistInterval: 0, sleeper: { await waits.sleep($0) })
    }

    func testEveryConnectionRefusedAtOnceIsOneWaitThenHalfTheConnections() async throws {
        let server = FakeServer(size: 64 * MiB)
        server.forcedStatuses = Array(repeating: 429, count: 8)
        server.forcedHeaders = ["Retry-After": "7"]
        let t = FakeTransport(server: server); t.autoComplete = false
        let waits = Waits()
        let m = manager(t, connections: 8, waits: waits); await m.start()
        let id = try await m.add(url: url)
        await expectTrue(await eventually { t.pendingCount() == 8 })

        t.releaseAll()
        await expectTrue(await eventually { await m.record(id)?.status == .retrying })
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(waits.all, [7], "the server's time, once for the whole burst")
        XCTAssertEqual(t.startedCount(), 8, "nothing is asked for during the wait")
        var record = await m.record(id)!
        XCTAssertEqual(record.chunks.map(\.attempts).max(), 0, "a refusal is not a failed attempt")
        XCTAssertEqual(record.lastError, "Server is busy (429): waiting 7 s, then 4 connection(s)")

        waits.release()
        await expectTrue(await eventually { t.pendingCount() == 4 })
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(t.pendingCount(), 4)

        await expectTrue(await eventually { t.releaseAll(); return await m.record(id)?.status == .completed })
        record = await m.record(id)!
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("data.bin")), server.data)
        XCTAssertNil(record.lastError)
    }

    func testAServerThatNeverStopsRefusingEndsTheDownloadAfterLongerAndLongerWaits() async throws {
        let server = FakeServer(size: 24 * MiB)
        server.forcedStatuses = Array(repeating: 429, count: 100)
        let waits = Waits(); waits.release()
        let m = manager(FakeTransport(server: server), connections: 1, waits: waits); await m.start()
        let id = try await m.add(url: url)
        await expectTrue(await waitStatus(m, id, .failed))
        XCTAssertEqual(waits.all, [2, 4, 8, 16, 32, 60, 60, 60, 60, 60])
        let record = await m.record(id)!
        XCTAssertTrue(record.lastError?.contains("429") ?? false, record.lastError ?? "")
    }
}

final class RetryAfterTests: XCTestCase {
    func testSecondsAndDates() {
        let now = Date(timeIntervalSince1970: 1_445_412_450)        // Wed, 21 Oct 2015 07:27:30 GMT
        XCTAssertEqual(RetryAfter.seconds(from: " 120 ", now: now), 120)
        XCTAssertEqual(RetryAfter.seconds(from: "Wed, 21 Oct 2015 07:28:00 GMT", now: now), 30)
        XCTAssertEqual(RetryAfter.seconds(from: "Wed, 21 Oct 2015 07:00:00 GMT", now: now), 0)
        XCTAssertNil(RetryAfter.seconds(from: "soon", now: now))
        XCTAssertNil(RetryAfter.seconds(from: "-5", now: now))
    }
}
