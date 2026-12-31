import XCTest
import DownloadSupport
@testable import HttpDownloadCore

final class ChunkOrderTests: XCTestCase {
    private func chunks(_ count: Int, done: Set<Int> = [], inFlight: Set<Int> = []) -> [ChunkState] {
        (0..<count).map {
            var c = ChunkState(index: $0, start: Int64($0 * 10), end: Int64($0 * 10 + 9))
            if done.contains($0) { c.phase = .done }
            if inFlight.contains($0) { c.phase = .inFlight }
            return c
        }
    }
    private func order(_ c: [ChunkState], sequential: Bool = false, firstAndLast: Bool = false, connections: Int = 2) -> [Int] {
        ChunkOrder.pending(c, priorities: .init(sequential: sequential, firstAndLast: firstAndLast), connections: connections)
    }

    func testWithoutPrioritiesTheFileFillsInSeveralPlaces() {
        XCTAssertEqual(order(chunks(8), connections: 4), [0, 2, 4, 6, 1, 3, 5, 7], "one stretch per connection")
        XCTAssertEqual(order(chunks(8, inFlight: [0, 4]), connections: 2), [1, 5, 2, 6, 3, 7])
        XCTAssertEqual(order(chunks(8, inFlight: [1, 2]), connections: 2), [4, 5, 0, 6, 3, 7], "the idle stretch first, then evenly")
        XCTAssertEqual(order(chunks(5, done: [1]), connections: 1), [0, 2, 3, 4])
    }
    func testFirstAndLastPutsBothEndsInFront() {
        XCTAssertEqual(Array(order(chunks(6), firstAndLast: true, connections: 1)), [0, 5, 1, 2, 3, 4])
        XCTAssertEqual(order(chunks(6, done: [0, 5]), firstAndLast: true, connections: 1), [1, 2, 3, 4])
        // A large file: two percent at each end, so that it can be seen on the bar and holds what a player reads first.
        XCTAssertEqual(Array(order(chunks(289), firstAndLast: true).prefix(12)),
                       [0, 288, 1, 287, 2, 286, 3, 285, 4, 284, 5, 283])
    }
    func testSequentialFillsFromTheStartAndStaysClose() {
        XCTAssertEqual(order(chunks(20), sequential: true), [0, 1, 2, 3])
        XCTAssertEqual(order(chunks(20, done: [1, 2, 3], inFlight: [0]), sequential: true), [], "waits for the slow one")
        XCTAssertEqual(order(chunks(20, done: [0, 1, 2]), sequential: true), [3, 4, 5, 6])
    }
    func testBothTogether() {
        XCTAssertEqual(order(chunks(20), sequential: true, firstAndLast: true), [0, 19, 1, 2, 3])
    }
}

final class PriorityManagerTests: ManagerTestCase {
    private func requested(_ t: FakeTransport) -> [Int] { t.startedSpecs().map(\.chunkIndex) }

    func testFirstAndLastAreAskedForFirstAndTheChoiceIsSaved() async throws {
        let server = FakeServer(size: 64 * MiB)
        let t = FakeTransport(server: server); t.autoComplete = false
        let m = makeManager(t, settings: settings(connections: 2)); await m.start()
        let id = try await m.add(url: url)
        await expectTrue(await eventually { t.pendingCount() == 2 })
        let count = await m.record(id)!.chunks.count
        XCTAssertGreaterThan(count, 6)

        try await m.setPriorities(id, .init(sequential: false, firstAndLast: true))
        t.release(id, requested(t)[0])
        await expectTrue(await eventually { t.startedCount() == 3 })
        XCTAssertEqual(requested(t)[2], count - 1, "the last chunk comes next")

        let saved = try DownloadPersistenceManager(rootDirectory: store).load()
        XCTAssertEqual(saved.first?.priorities, .init(sequential: false, firstAndLast: true))
    }

    func testASequentialDownloadStillCompletesByteForByte() async throws {
        let server = FakeServer(size: 64 * MiB)
        let t = FakeTransport(server: server); t.autoComplete = false
        let m = makeManager(t, settings: settings(connections: 2)); await m.start()
        let id = try await m.add(url: url)
        await expectTrue(await eventually { t.pendingCount() == 2 })
        try await m.setPriorities(id, .init(sequential: true, firstAndLast: true))
        await expectTrue(await eventually { t.releaseAll(); return await m.record(id)?.status == .completed })
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("data.bin")), server.data)
        XCTAssertEqual(Set(requested(t)).count, requested(t).count, "no chunk was asked for twice")
    }
}
