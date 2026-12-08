import XCTest
import DownloadSupport
@testable import HttpDownloadCore

/// Removing a download while its pieces are being joined into the final file. The assembly task cannot be stopped,
/// so the manager must tidy up after it: no stray file when the file was to be deleted, no lost file when it was to be kept.
final class ManagerRemoveWhileAssemblingTests: ManagerTestCase {
    private func persistedAssemblingDownload(_ server: FakeServer) throws -> HttpDownloadRecord {
        let pm = DownloadPersistenceManager(rootDirectory: store)
        var rec = HttpDownloadRecord(originalURL: url, filename: "data.bin", connectionCount: 4)
        rec.totalBytes = Int64(server.data.count); rec.acceptsRanges = true; rec.validators = Validators(etag: "\"v1\"")
        rec.chunks = ChunkPlanner.plan(totalBytes: rec.totalBytes, acceptsRanges: true, connections: 4)
        try fm.createDirectory(at: pm.partsDirectory(for: rec.id), withIntermediateDirectories: true)
        for i in rec.chunks.indices {
            rec.chunks[i].phase = .done
            let c = rec.chunks[i]
            try server.data.subdata(in: Int(c.start)..<Int(c.end + 1)).write(to: pm.partURL(for: rec.id, chunk: c.index))
        }
        rec.status = .assembling
        try pm.save([rec])
        return rec
    }

    private func finishedFiles() -> [String] {
        ((try? fm.contentsOfDirectory(atPath: downloads.path)) ?? []).filter { $0 != ".incoming" }
    }

    private func partsExist(_ rec: HttpDownloadRecord) -> Bool {
        fm.fileExists(atPath: DownloadPersistenceManager(rootDirectory: store).partsDirectory(for: rec.id).path)
    }

    func testRemovingWithFileDeletionLeavesNothingBehind() async throws {
        let server = FakeServer(size: 8 * MiB)
        let rec = try persistedAssemblingDownload(server)
        let m = makeManager(FakeTransport(server: server))
        let gate = TestGate()
        await m.setAssemblyGate { await gate.wait() }
        await m.start()
        await expectTrue(await waitStatus(m, rec.id, .assembling))

        try await m.remove(rec.id, deleteFiles: true)
        await expectNil(await m.record(rec.id))
        await expectEqual(await m.pendingAssemblyCount, 1)                     // still running; nothing was pulled from under it

        await gate.release()
        await expectTrue(await eventually { await m.pendingAssemblyCount == 0 })
        XCTAssertEqual(finishedFiles(), [], "the finished file must not be left behind")
        XCTAssertFalse(partsExist(rec))
        await expectNil(await m.record(rec.id))
    }

    func testRemovingAndKeepingTheFileStillDeliversTheFile() async throws {
        let server = FakeServer(size: 8 * MiB)
        let rec = try persistedAssemblingDownload(server)
        let m = makeManager(FakeTransport(server: server))
        let gate = TestGate()
        await m.setAssemblyGate { await gate.wait() }
        await m.start()
        await expectTrue(await waitStatus(m, rec.id, .assembling))

        try await m.remove(rec.id, deleteFiles: false)
        await gate.release()
        await expectTrue(await eventually { await m.pendingAssemblyCount == 0 })

        XCTAssertEqual(finishedFiles(), ["data.bin"])
        XCTAssertEqual(try Data(contentsOf: downloads.appendingPathComponent("data.bin")), server.data)
        XCTAssertFalse(partsExist(rec))
        await expectNil(await m.record(rec.id))
    }

    func testOtherDownloadsAreUnaffected() async throws {
        let server = FakeServer(size: 8 * MiB)
        let rec = try persistedAssemblingDownload(server)
        let m = makeManager(FakeTransport(server: server))
        let gate = TestGate()
        await m.setAssemblyGate { await gate.wait() }
        await m.start()
        await expectTrue(await waitStatus(m, rec.id, .assembling))
        let other = try await m.add(url: URL(string: "https://files.example/pub/other.bin")!)

        try await m.remove(rec.id, deleteFiles: true)
        await gate.release()
        await expectTrue(await eventually { await m.pendingAssemblyCount == 0 })
        await expectTrue(await m.record(other) != nil)
    }
}
