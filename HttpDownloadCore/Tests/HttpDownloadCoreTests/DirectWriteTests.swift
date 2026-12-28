import XCTest
import DownloadSupport
@testable import HttpDownloadCore

/// Downloads are written into their file in the downloads folder while they arrive.
final class DirectWriteTests: ManagerTestCase {
    private func file(_ name: String = "data.bin") -> URL { downloads.appendingPathComponent(name) }

    /// Starts a download whose requests stay open until released.
    private func held(_ server: FakeServer, connections: Int = 2) async throws -> (FakeTransport, HttpDownloadManager, UUID) {
        let t = FakeTransport(server: server); t.autoComplete = false
        let m = makeManager(t, settings: settings(connections: connections)); await m.start()
        let id = try await m.add(url: url)
        await expectTrue(await eventually { t.pendingCount() == connections })
        return (t, m, id)
    }

    private func finish(_ t: FakeTransport, _ m: HttpDownloadManager, _ id: UUID) async {
        await expectTrue(await eventually { t.releaseAll(); return await m.record(id)?.status == .completed })
    }

    func testTheFileHasItsFinalNameAndSizeFromTheStartAndFillsInPlace() async throws {
        let server = FakeServer(size: 24 * MiB)
        let (t, m, id) = try await held(server)
        XCTAssertEqual(try Data(contentsOf: file()).count, server.data.count)
        let record = await m.record(id)!
        XCTAssertEqual(record.targetFilename, "data.bin")
        XCTAssertNil(record.finalFilename, "nothing may treat it as finished yet")

        let second = t.startedSpecs()[1]
        t.release(id, second.chunkIndex)
        let range = Int(second.range!.lowerBound)..<Int(second.range!.upperBound + 1)
        await expectTrue(await eventually { (try? Data(contentsOf: self.file()))?.subdata(in: range) == server.data.subdata(in: range) })

        await finish(t, m, id)
        XCTAssertEqual(try Data(contentsOf: file()), server.data)
        let done = await m.record(id)!
        XCTAssertEqual(done.finalFilename, "data.bin")
        XCTAssertFalse(fm.fileExists(atPath: store.appendingPathComponent("Parts/\(id.uuidString)").path))
    }

    func testAFileDeletedDuringTheDownloadIsDownloadedAgain() async throws {
        let server = FakeServer(size: 24 * MiB)
        let (t, m, id) = try await held(server)
        t.release(id, t.startedSpecs()[0].chunkIndex)
        await expectTrue(await eventually { await m.record(id)!.chunksDone == 1 })
        try fm.removeItem(at: file())
        await finish(t, m, id)
        XCTAssertEqual(try Data(contentsOf: file()), server.data)
    }

    func testRemovingAnUnfinishedDownloadDeletesItsFile() async throws {
        let (_, m, id) = try await held(FakeServer(size: 24 * MiB))
        XCTAssertTrue(fm.fileExists(atPath: file().path))
        try await m.remove(id, deleteFiles: false)
        XCTAssertFalse(fm.fileExists(atPath: file().path), "a half-written file is of no use")
    }

    func testAFinishedFileIsKeptUnlessAskedAndASecondDownloadGetsAnotherName() async throws {
        let t = FakeTransport(server: FakeServer(size: 4 * MiB))
        let m = makeManager(t); await m.start()
        let first = try await m.add(url: url)
        await expectTrue(await waitStatus(m, first, .completed))
        let second = try await m.add(url: URL(string: "https://example.com/other/data.bin")!)
        await expectTrue(await waitStatus(m, second, .completed))
        let name = await m.record(second)!.finalFilename!
        XCTAssertNotEqual(name, "data.bin")
        try await m.remove(first, deleteFiles: false)
        XCTAssertTrue(fm.fileExists(atPath: file().path))
        try await m.remove(second, deleteFiles: true)
        XCTAssertFalse(fm.fileExists(atPath: file(name).path))
    }

    func testAFullDiskAsksForAttention() async throws {
        let (t, m, id) = try await held(FakeServer(size: 24 * MiB))
        let spec = t.startedSpecs()[0]
        t.emit(.failed(id: id, chunk: spec.chunkIndex, token: spec.token,
                       failure: TransportFailure(kind: .outOfSpace, message: "full")))
        await expectTrue(await waitStatus(m, id, .needsAttention))
        let record = await m.record(id)!
        XCTAssertEqual(record.attention, .insufficientSpace)
    }

    func testPartlyDownloadedPartsOfAnEarlierVersionKeepTheirProgress() async throws {
        let server = FakeServer(size: 24 * MiB)
        let persistence = DownloadPersistenceManager(rootDirectory: store)
        var old = HttpDownloadRecord(originalURL: url, filename: "data.bin", connectionCount: 4)
        old.totalBytes = Int64(server.data.count); old.acceptsRanges = true; old.validators = Validators(etag: "\"v1\"")
        old.chunks = ChunkPlanner.plan(totalBytes: old.totalBytes, acceptsRanges: true, connections: 4)
        try fm.createDirectory(at: persistence.partsDirectory(for: old.id), withIntermediateDirectories: true)
        for i in [0, 2] {
            old.chunks[i].phase = .done
            let c = old.chunks[i]
            try server.data.subdata(in: Int(c.start)..<Int(c.end + 1)).write(to: persistence.partURL(for: old.id, chunk: c.index))
        }
        old.status = .downloading
        try persistence.save([old])

        let t = FakeTransport(server: server)
        let m = makeManager(t); await m.start()
        await expectTrue(await waitStatus(m, old.id, .completed))
        XCTAssertFalse(t.startedSpecs().contains { $0.chunkIndex == 0 || $0.chunkIndex == 2 }, "not fetched twice")
        XCTAssertEqual(try Data(contentsOf: file()), server.data)
        XCTAssertNil(persistence.partLength(for: old.id, chunk: 0))
    }

    func testAPartThatCannotBeMovedIsFetchedAgainAndNeverLeftAsAHole() async throws {
        let server = FakeServer(size: 24 * MiB)
        let persistence = DownloadPersistenceManager(rootDirectory: store)
        var old = HttpDownloadRecord(originalURL: url, filename: "data.bin", connectionCount: 4)
        old.totalBytes = Int64(server.data.count); old.acceptsRanges = true; old.validators = Validators(etag: "\"v1\"")
        old.chunks = ChunkPlanner.plan(totalBytes: old.totalBytes, acceptsRanges: true, connections: 4)
        try fm.createDirectory(at: persistence.partsDirectory(for: old.id), withIntermediateDirectories: true)
        for i in old.chunks.indices {
            old.chunks[i].phase = .done
            let c = old.chunks[i]
            try server.data.subdata(in: Int(c.start)..<Int(c.end + 1)).write(to: persistence.partURL(for: old.id, chunk: c.index))
        }
        old.status = .assembling        // every part present: the old version was about to join them
        try persistence.save([old])

        let t = FakeTransport(server: server)
        let m = makeManager(t)
        let broken = old.chunks[1].start
        await m.setPartCopier { part, file, offset in
            if offset == broken { throw CocoaError(.fileReadUnknown) }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: try Data(contentsOf: part))
            try handle.close()
        }
        await m.start()
        await expectTrue(await waitStatus(m, old.id, .completed))
        XCTAssertEqual(try Data(contentsOf: file()), server.data)
        XCTAssertEqual(t.startedSpecs().map(\.chunkIndex), [old.chunks[1].index])
    }

    func testASingleWholePartOfAnEarlierVersionBecomesTheFileWithoutTheNetwork() async throws {
        let server = FakeServer(size: 4 * MiB)
        let persistence = DownloadPersistenceManager(rootDirectory: store)
        var old = HttpDownloadRecord(originalURL: url, filename: "data.bin", connectionCount: 4)
        old.totalBytes = Int64(server.data.count); old.acceptsRanges = false
        old.chunks = ChunkPlanner.plan(totalBytes: old.totalBytes, acceptsRanges: false, connections: 4)
        old.chunks[0].phase = .done; old.status = .assembling
        try fm.createDirectory(at: persistence.partsDirectory(for: old.id), withIntermediateDirectories: true)
        try server.data.write(to: persistence.partURL(for: old.id, chunk: 0))
        try persistence.save([old])

        let t = FakeTransport(server: server)
        let m = makeManager(t); await m.start()
        await expectTrue(await waitStatus(m, old.id, .completed))
        XCTAssertEqual(t.startedCount(), 0)
        XCTAssertEqual(try Data(contentsOf: file()), server.data)
    }

    func testActiveTimeSurvivesARestart() async throws {
        let persistence = DownloadPersistenceManager(rootDirectory: store)
        var old = HttpDownloadRecord(originalURL: url, filename: "data.bin", connectionCount: 4)
        old.status = .completed; old.totalBytes = 10; old.finalFilename = "data.bin"; old.activeSeconds = 42
        try persistence.save([old])
        let m = makeManager(FakeTransport(server: FakeServer(size: 1))); await m.start()
        let statistics = await m.statistics(for: old.id)
        XCTAssertEqual(statistics?.activeSeconds, 42)
    }
}

final class ResponseGateTests: XCTestCase {
    private func answer(_ status: Int, _ range: String? = nil) -> HTTPResponseInfo {
        HTTPResponseInfo(statusCode: status, headers: range.map { ["Content-Range": $0] } ?? [:])
    }

    func testOnlyAnAnswerThatStartsWhereAskedIsWritten() {
        XCTAssertTrue(ResponseGate.accepts(answer(206, "bytes 100-199/500"), range: 100...199))
        XCTAssertFalse(ResponseGate.accepts(answer(206, "bytes 1000-1099/5000"), range: 100...199))
        XCTAssertFalse(ResponseGate.accepts(answer(206), range: 100...199))
        XCTAssertFalse(ResponseGate.accepts(answer(200), range: 100...199), "the whole file instead of a piece")
        XCTAssertTrue(ResponseGate.accepts(answer(200), range: nil))
        for status in [206, 301, 403, 416, 429, 503] { XCTAssertFalse(ResponseGate.accepts(answer(status), range: nil), "\(status)") }
    }
}
