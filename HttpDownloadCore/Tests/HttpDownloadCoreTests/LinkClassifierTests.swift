import XCTest
@testable import HttpDownloadCore

final class LinkClassifierTests: XCTestCase {
    // MARK: extractLinks

    func testSplitsOnSpacesNewlinesAndTabs() {
        let text = "https://a.example/one.zip  https://b.example/two.zip\nhttps://c.example/three.zip\t\r\n\r\nmagnet:?xt=urn:btih:abc"
        XCTAssertEqual(LinkClassifier.extractLinks(from: text), [
            "https://a.example/one.zip", "https://b.example/two.zip", "https://c.example/three.zip", "magnet:?xt=urn:btih:abc",
        ])
    }

    func testTrimsQuotesBracketsAndListPunctuationAroundLinks() {
        let text = "<https://a.example/x.zip>, \"https://b.example/y.zip\"; 'https://c.example/z.zip' \u{201C}https://d.example/w.zip\u{201D}"
        XCTAssertEqual(LinkClassifier.extractLinks(from: text), [
            "https://a.example/x.zip", "https://b.example/y.zip", "https://c.example/z.zip", "https://d.example/w.zip",
        ])
    }

    func testDropsEmptyPiecesAndExactDuplicatesKeepingTheFirstPosition() {
        let text = "  \n https://a.example/x.zip https://b.example/y.zip https://a.example/x.zip ,, "
        XCTAssertEqual(LinkClassifier.extractLinks(from: text), ["https://a.example/x.zip", "https://b.example/y.zip"])
    }

    func testEmptyAndBlankTextHaveNoLinks() {
        XCTAssertEqual(LinkClassifier.extractLinks(from: ""), [])
        XCTAssertEqual(LinkClassifier.extractLinks(from: " \n\t "), [])
    }

    // MARK: classify

    func testMagnetLinks() {
        XCTAssertEqual(LinkClassifier.classify("magnet:?xt=urn:btih:0123456789abcdef"), .magnet)
        XCTAssertEqual(LinkClassifier.classify("MAGNET:?xt=urn:btih:0123456789abcdef"), .magnet)
        XCTAssertEqual(LinkClassifier.classify("magnet:"), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify("magnet:?"), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify("magnet:xt=urn:btih:abc"), .unsupported(.invalid))
    }

    func testTorrentFileNamesAreTorrentsEvenWithAQueryOrCapitals() {
        XCTAssertEqual(LinkClassifier.classify("https://x.example/files/a.torrent"), .torrentFileURL)
        XCTAssertEqual(LinkClassifier.classify("http://x.example/files/A.TORRENT"), .torrentFileURL)
        XCTAssertEqual(LinkClassifier.classify("https://x.example/b.torrent?token=1&x=2"), .torrentFileURL)
    }

    func testNamesInTheQueryOrInTheMiddleOfThePathDoNotCount() {
        XCTAssertEqual(LinkClassifier.classify("https://x.example/get?file=b.torrent"), .httpURL)
        XCTAssertEqual(LinkClassifier.classify("https://x.example/b.torrent/download"), .httpURL)
        XCTAssertEqual(LinkClassifier.classify("https://x.example/torrent"), .httpURL)
    }

    func testOrdinaryWebLinksNeedAProbe() {
        XCTAssertEqual(LinkClassifier.classify("https://x.example/file.zip"), .httpURL)
        XCTAssertEqual(LinkClassifier.classify("http://x.example:8080/file/1048576"), .httpURL)
        XCTAssertEqual(LinkClassifier.classify("HTTPS://X.example/download.php?id=7"), .httpURL)
        XCTAssertEqual(LinkClassifier.classify("https://x.example"), .httpURL)
    }

    func testEverythingElseIsUnsupported() {
        XCTAssertEqual(LinkClassifier.classify("ftp://x.example/file.zip"), .unsupported(.scheme))
        XCTAssertEqual(LinkClassifier.classify("file:///private/var/a.torrent"), .unsupported(.scheme))
        XCTAssertEqual(LinkClassifier.classify("example.com/file.zip"), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify("not a link"), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify("http://"), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify("https:///file.zip"), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify(""), .unsupported(.invalid))
        XCTAssertEqual(LinkClassifier.classify("   "), .unsupported(.invalid))
    }

    func testHttpURLOnlyForWebLinks() {
        XCTAssertEqual(LinkClassifier.httpURL(from: " <https://x.example/a.zip> ")?.absoluteString, "https://x.example/a.zip")
        XCTAssertEqual(LinkClassifier.httpURL(from: "https://x.example/a.torrent")?.absoluteString, "https://x.example/a.torrent")
        XCTAssertNil(LinkClassifier.httpURL(from: "magnet:?xt=urn:btih:abc"))
        XCTAssertNil(LinkClassifier.httpURL(from: "ftp://x.example/a.zip"))
    }

    // MARK: Content-Type

    func testTorrentContentTypes() {
        XCTAssertTrue(LinkClassifier.isTorrentContentType("application/x-bittorrent"))
        XCTAssertTrue(LinkClassifier.isTorrentContentType("Application/X-BitTorrent; charset=binary"))
        XCTAssertFalse(LinkClassifier.isTorrentContentType("application/octet-stream"))
        XCTAssertFalse(LinkClassifier.isTorrentContentType("text/html"))
        XCTAssertFalse(LinkClassifier.isTorrentContentType(""))
        XCTAssertFalse(LinkClassifier.isTorrentContentType(nil))
    }

    func testProbeResultOutcome() {
        func probe(_ contentType: String?) -> ProbeResult {
            ProbeResult(finalURL: URL(string: "https://x.example/a")!, totalBytes: 100, acceptsRanges: true, validators: Validators(),
                        contentType: contentType, suggestedFilename: "a")
        }
        XCTAssertEqual(LinkClassifier.outcome(of: probe("application/x-bittorrent")), .torrent)
        XCTAssertEqual(LinkClassifier.outcome(of: probe("application/zip")), .notTorrent)
        XCTAssertEqual(LinkClassifier.outcome(of: probe(nil)), .notTorrent)
    }
}
