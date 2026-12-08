import XCTest
import DownloadSupport
@testable import HttpDownloadCore

final class ListPresentationTests: XCTestCase {
    private func record(_ status: UnifiedStatus = .downloading) -> HttpDownloadRecord {
        var r = HttpDownloadRecord(originalURL: URL(string: "https://f.example/data.bin")!, filename: "data.bin", connectionCount: 4,
                                   createdAt: Date(timeIntervalSince1970: 1_000))
        r.status = status
        r.totalBytes = 1_000
        return r
    }

    // MARK: groups

    func testEveryStatusHasTheGroupTheDecisionSays() {
        let expected: [UnifiedStatus: HttpListGroup] = [
            .probing: .downloading, .downloading: .downloading, .retrying: .downloading, .assembling: .downloading,
            .completed: .finished,
            .queued: .paused, .paused: .paused, .failed: .paused, .needsAttention: .paused,
        ]
        XCTAssertEqual(Set(expected.keys), Set(UnifiedStatus.allCases), "a new status needs a decision")
        for status in UnifiedStatus.allCases { XCTAssertEqual(status.httpListGroup, expected[status], "\(status)") }
    }

    func testPauseAndResumeRulesMatchTheEngine() {
        let pausable: Set<UnifiedStatus> = [.queued, .probing, .downloading, .retrying]
        for status in UnifiedStatus.allCases {
            XCTAssertEqual(status.httpCanPause, pausable.contains(status), "pause \(status)")
            XCTAssertEqual(status.httpCanResume, status == .paused, "resume \(status)")
        }
    }

    // MARK: entries

    func testEntryIgnoresProgressButNotStructure() {
        var r = record()
        let before = HttpListEntry(r)

        r.chunks = [ChunkState(index: 0, start: 0, end: 499, phase: .inFlight, attempts: 0, bytesReceived: 250)]
        r.retryCount = 3
        r.lastError = "temporary"
        XCTAssertEqual(HttpListEntry(r), before, "progress must not rebuild the list")

        var changed = r; changed.status = .paused
        XCTAssertNotEqual(HttpListEntry(changed), before)
        changed = r; changed.filename = "other.bin"
        XCTAssertNotEqual(HttpListEntry(changed), before)
        changed = r; changed.totalBytes = 2_000
        XCTAssertNotEqual(HttpListEntry(changed), before)
        changed = r; changed.isInsecure.toggle()
        XCTAssertNotEqual(HttpListEntry(changed), before)
    }

    func testEntryCarriesTheRecordsIdentity() {
        let r = record(.paused)
        let entry = HttpListEntry(r)
        XCTAssertEqual(entry.id, r.id)
        XCTAssertEqual(entry.group, .paused)
        XCTAssertEqual(entry.sortKey, ListSortKey(name: "data.bin", creationDate: r.createdAt, addedDate: r.createdAt, size: 1_000))
    }

    func testUnknownSizeSortsAsZero() {
        var r = record(); r.totalBytes = nil
        XCTAssertEqual(HttpListEntry(r).sortKey.size, 0)
        r.totalBytes = -5
        XCTAssertEqual(HttpListEntry(r).sortKey.size, 0)
    }

    // MARK: ordering

    func testOrderingMatchesTheTorrentList() {
        let old = Date(timeIntervalSince1970: 100), new = Date(timeIntervalSince1970: 200)
        let a = ListSortKey(name: "alpha", creationDate: old, addedDate: new, size: 10)
        let b = ListSortKey(name: "Beta", creationDate: new, addedDate: old, size: 20)

        XCTAssertTrue(ListOrdering.precedes(a, b, by: .name))
        XCTAssertFalse(ListOrdering.precedes(b, a, by: .name))
        XCTAssertTrue(ListOrdering.precedes(b, a, by: .creationDate), "newest first")
        XCTAssertTrue(ListOrdering.precedes(a, b, by: .addedDate), "newest first")
        XCTAssertTrue(ListOrdering.precedes(b, a, by: .size), "largest first")
        for field in [ListSortField.name, .creationDate, .addedDate, .size] {
            XCTAssertFalse(ListOrdering.precedes(a, a, by: field), "equal keys never precede each other")
        }
    }

    func testNamesAreComparedIgnoringCase() {
        let when = Date()
        let lower = ListSortKey(name: "apple", creationDate: when, addedDate: when, size: 0)
        let upper = ListSortKey(name: "BANANA", creationDate: when, addedDate: when, size: 0)
        XCTAssertTrue(ListOrdering.precedes(lower, upper, by: .name))
        XCTAssertFalse(ListOrdering.precedes(upper, lower, by: .name))
    }

    // MARK: problem texts

    func testProblemDescriptions() {
        var r = record(.needsAttention)
        r.attention = .accessDenied
        XCTAssertEqual(r.problemDescription, "Access denied or the link has expired")
        r.attention = nil; r.lastError = "Something specific"
        XCTAssertEqual(r.problemDescription, "Something specific")
        r.lastError = nil
        XCTAssertEqual(r.problemDescription, "Needs your attention")

        r.status = .failed
        XCTAssertEqual(r.problemDescription, "The download failed")
        r.lastError = "The file could not be assembled."
        XCTAssertEqual(r.problemDescription, "The file could not be assembled.")

        for status in UnifiedStatus.allCases where status != .failed && status != .needsAttention {
            r.status = status
            XCTAssertNil(r.problemDescription, "\(status)")
        }
    }

    func testEveryAttentionReasonHasWords() {
        let all: [AttentionReason] = [.accessDenied, .authenticationRequired, .fileChanged, .insufficientSpace, .rangeUnreliable]
        XCTAssertEqual(Set(all.map(\.userDescription)).count, all.count)
        XCTAssertTrue(all.allSatisfy { !$0.userDescription.isEmpty })
    }
}
