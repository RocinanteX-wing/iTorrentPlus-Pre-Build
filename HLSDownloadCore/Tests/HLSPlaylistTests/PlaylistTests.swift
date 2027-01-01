import XCTest
@testable import HLSPlaylist

private let base = URL(string: "https://media.example.com/show/index.m3u8?token=abc")!

private func media(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> MediaPlaylist {
    guard case .media(let playlist) = try PlaylistParser.parse(text, url: base) else {
        XCTFail("not a media playlist", file: file, line: line); throw PlaylistError.notAPlaylist
    }
    return playlist
}
private func master(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> MasterPlaylist {
    guard case .master(let playlist) = try PlaylistParser.parse(text, url: base) else {
        XCTFail("not a master playlist", file: file, line: line); throw PlaylistError.notAPlaylist
    }
    return playlist
}
private func lines(_ values: String...) -> String { (["#EXTM3U"] + values).joined(separator: "\n") }
private func short(_ tags: String...) -> String {
    (["#EXTM3U", "#EXT-X-TARGETDURATION:10"] + tags + ["#EXTINF:10,", "a.ts", "#EXT-X-ENDLIST"]).joined(separator: "\n")
}

/// The examples of RFC 8216, section 8.
final class StandardExampleTests: XCTestCase {
    func testSimpleMediaPlaylist() throws {
        let p = try media("""
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXT-X-VERSION:3
        #EXTINF:9.009,
        http://media.example.com/first.ts
        #EXTINF:9.009,
        http://media.example.com/second.ts
        #EXTINF:3.003,
        http://media.example.com/third.ts
        #EXT-X-ENDLIST
        """)
        XCTAssertEqual(p.version, 3)
        XCTAssertEqual(p.targetDuration, 10)
        XCTAssertEqual(p.segments.map(\.url.lastPathComponent), ["first.ts", "second.ts", "third.ts"])
        XCTAssertEqual(p.segments.map(\.sequence), [0, 1, 2])
        XCTAssertEqual(p.duration, 21.021, accuracy: 0.0001)
        XCTAssertEqual(StreamVerdict.of(p), .vod)
    }

    func testLiveMediaPlaylist() throws {
        let p = try media("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:8
        #EXT-X-MEDIA-SEQUENCE:2680

        #EXTINF:7.975,
        https://priv.example.com/fileSequence2680.ts
        #EXTINF:7.941,
        https://priv.example.com/fileSequence2681.ts
        """)
        XCTAssertEqual(p.segments.map(\.sequence), [2680, 2681])
        XCTAssertEqual(StreamVerdict.of(p), .live)
        XCTAssertEqual(StreamVerdict.live.message, "Live streams are not supported yet.")
    }

    func testEncryptedSegmentsWithAChangingKey() throws {
        let p = try media("""
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA-SEQUENCE:7794
        #EXT-X-TARGETDURATION:15

        #EXT-X-KEY:METHOD=AES-128,URI="https://priv.example.com/key.php?r=52"

        #EXTINF:2.833,
        http://media.example.com/fileSequence52-A.ts
        #EXTINF:15.0,
        http://media.example.com/fileSequence52-B.ts

        #EXT-X-KEY:METHOD=AES-128,URI="https://priv.example.com/key.php?r=53"

        #EXTINF:15.0,
        http://media.example.com/fileSequence53-A.ts
        #EXT-X-ENDLIST
        """)
        XCTAssertEqual(p.segments.map { $0.keys.first?.url?.query }, ["r=52", "r=52", "r=53"])
        XCTAssertNil(p.segments[0].keys[0].iv, "the sequence number serves as the vector")
        XCTAssertEqual(StreamVerdict.of(p), .vod)
    }

    func testMasterPlaylist() throws {
        let m = try master("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1280000,AVERAGE-BANDWIDTH=1000000
        http://example.com/low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=7680000,AVERAGE-BANDWIDTH=6000000
        http://example.com/hi.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=65000,CODECS="mp4a.40.5"
        http://example.com/audio-only.m3u8
        """)
        XCTAssertEqual(m.variants.map(\.bandwidth), [1_280_000, 7_680_000, 65_000])
        XCTAssertEqual(HLSPlanner.options(in: m).map(\.url.lastPathComponent), ["hi.m3u8", "low.m3u8"])
        XCTAssertEqual(HLSPlanner.select(.lowest, in: m)?.url.lastPathComponent, "low.m3u8")
        XCTAssertEqual(StreamVerdict.of(m), .vod)
    }

    func testPreviewOnlyListsAreIgnored() throws {
        let m = try master(lines("#EXT-X-STREAM-INF:BANDWIDTH=1280000", "low/audio-video.m3u8",
                                 "#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=86000,URI=\"low/iframe.m3u8\""))
        XCTAssertEqual(m.variants.map(\.url.absoluteString), ["https://media.example.com/show/low/audio-video.m3u8"])
    }

    func testAlternativeAudio() throws {
        let m = try master("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English", DEFAULT=YES,AUTOSELECT=YES,LANGUAGE="en", URI="main/english.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Deutsch", DEFAULT=NO,AUTOSELECT=YES,LANGUAGE="de", URI="main/german.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1280000,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aac"
        low/video-only.m3u8
        """)
        let v = m.variants[0]
        XCTAssertEqual(v.codecs, ["avc1.4d401e", "mp4a.40.2"], "a quoted list keeps its commas")
        XCTAssertEqual(HLSPlanner.audio(for: v, in: m)?.name, "English")
        XCTAssertEqual(HLSPlanner.audio(for: v, in: m, preferredLanguage: "de-DE")?.name, "Deutsch")
        XCTAssertEqual(HLSPlanner.audio(for: v, in: m, preferredLanguage: "fr")?.name, "English")
    }
}

final class ParserTests: XCTestCase {
    func testByteOrderMarkAndWindowsLineEndings() throws {
        let p = try media("\u{FEFF}#EXTM3U\r\n#EXT-X-TARGETDURATION:4\r\n#EXTINF:4,title, with comma\r\nseg.ts\r\n#EXT-X-ENDLIST\r\n")
        XCTAssertEqual(p.segments.map(\.url.absoluteString), ["https://media.example.com/show/seg.ts"])
        XCTAssertTrue(p.hasEndList)
    }

    func testByteRangesContinueWhereThePreviousOneEnded() throws {
        let p = try media(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-MAP:URI=\"all.mp4\",BYTERANGE=\"700@0\"",
                                "#EXTINF:10,", "#EXT-X-BYTERANGE:1000@700", "all.mp4",
                                "#EXTINF:10,", "#EXT-X-BYTERANGE:500", "all.mp4", "#EXT-X-ENDLIST"))
        XCTAssertEqual(p.segments.map(\.byteRange), [ByteRange(offset: 700, length: 1000), ByteRange(offset: 1700, length: 500)])
        XCTAssertEqual(p.segments[0].initSection?.byteRange, ByteRange(offset: 0, length: 700))
    }

    func testKeysAndVectorsAndTurningEncryptionOff() throws {
        let p = try media(lines("#EXT-X-TARGETDURATION:10",
                                "#EXT-X-KEY:METHOD=AES-128,URI=\"k\",IV=0x000102030405060708090a0b0c0d0e0f", "#EXTINF:10,", "a.ts",
                                "#EXT-X-KEY:METHOD=NONE", "#EXTINF:10,", "b.ts", "#EXT-X-ENDLIST"))
        XCTAssertEqual(p.segments[0].keys.first?.iv, Data(0...15))
        XCTAssertEqual(p.segments[0].keys.first?.url?.absoluteString, "https://media.example.com/show/k")
        XCTAssertTrue(p.segments[1].keys.isEmpty)
    }

    func testAddressesWithSpacesAreAccepted() throws {
        let p = try media(lines("#EXT-X-TARGETDURATION:10", "#EXTINF:10,", "my clip 1.ts", "#EXT-X-ENDLIST"))
        XCTAssertEqual(p.segments[0].url.absoluteString, "https://media.example.com/show/my%20clip%201.ts")
    }

    private func assertRejected(_ text: String, _ expected: PlaylistError? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PlaylistParser.parse(text, url: base), file: file, line: line) { error in
            if let expected { XCTAssertEqual(error as? PlaylistError, expected, file: file, line: line) }
        }
    }

    func testThingsThatAreRejected() {
        assertRejected("<!DOCTYPE html><html></html>", .notAPlaylist)
        assertRejected("", .notAPlaylist)
        assertRejected(lines("#EXTINF:10,", "a.ts"), .missingTargetDuration)
        assertRejected(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-STREAM-INF:BANDWIDTH=1", "v.m3u8"), .mixedPlaylist)
        assertRejected(lines("#EXT-X-DEFINE:NAME=\"a\",VALUE=\"b\""), .usesVariables)
        assertRejected(lines("#EXT-X-TARGETDURATION:10", "a.ts"))
        assertRejected(lines("#EXT-X-STREAM-INF:RESOLUTION=1x1", "v.m3u8"))
        assertRejected(lines("#EXT-X-TARGETDURATION:10", "#EXTINF:10,", "#EXT-X-BYTERANGE:5", "a.ts"))
        assertRejected(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-KEY:METHOD=AES-128,URI=\"k\",IV=0x12", "#EXTINF:1,", "a.ts"))
    }

    func testAPlaylistCannotPointAtLocalFiles() {
        assertRejected(lines("#EXT-X-TARGETDURATION:10", "#EXTINF:10,", "file:///etc/passwd", "#EXT-X-ENDLIST"))
        assertRejected(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-MAP:URI=\"file:///x\"", "#EXTINF:1,", "a.ts"))
        assertRejected(lines("#EXT-X-STREAM-INF:BANDWIDTH=1", "data:text/plain,hi"))
    }

    func testUnknownTagsCommentsAndOddNumbersDoNotStopTheParser() throws {
        XCTAssertNoThrow(try media(short("#EXT-X-SOMETHING-NEW:1", "# a comment", "#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00Z")))
        let huge = lines("#EXT-X-TARGETDURATION:10", "#EXTINF:10,", "#EXT-X-BYTERANGE:9223372036854775807@10", "a.ts")
        assertRejected(huge)
    }
}

final class HostileInputTests: XCTestCase {
    /// A playlist comes from a server nobody controls: whatever it says, the parser must answer or throw, never crash.
    func testRandomCombinationsOfAwkwardLines() throws {
        let pieces = ["#EXTM3U", "#EXT-X-TARGETDURATION:", "#EXT-X-TARGETDURATION:10", "#EXT-X-MEDIA-SEQUENCE:9223372036854775807",
                      "#EXTINF:", "#EXTINF:1e400,", "#EXTINF:10,", "#EXTINF:nan,", "#EXT-X-BYTERANGE:", "#EXT-X-BYTERANGE:1@",
                      "#EXT-X-BYTERANGE:9223372036854775807@9223372036854775807", "#EXT-X-KEY:METHOD=AES-128,URI=\"", "#EXT-X-KEY:",
                      "#EXT-X-KEY:METHOD=AES-128,IV=0x", "#EXT-X-MAP:URI=", "#EXT-X-STREAM-INF:BANDWIDTH=9223372036854775807",
                      "#EXT-X-STREAM-INF:BANDWIDTH=1,RESOLUTION=x,CODECS=\"", "#EXT-X-MEDIA:TYPE=AUDIO,=,\"", "#EXT-X-ENDLIST",
                      "a.ts", "http://", "https://h/%zz", "\u{0}", "\"", "=,=,", "#EXT", "é.ts", ""]
        var state: UInt64 = 0x9E3779B97F4A7C15
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(bound))
        }
        var parsed = 0
        for _ in 0..<12_000 {
            let text = (["#EXTM3U"] + (0..<next(9)).map { _ in pieces[next(pieces.count)] }).joined(separator: "\n")
            guard let playlist = try? PlaylistParser.parse(text, url: base) else { continue }
            parsed += 1
            switch playlist {
            case .media(let p): _ = (StreamVerdict.of(p), p.duration)
            case .master(let m):
                _ = (StreamVerdict.of(m), HLSPlanner.select(.height(720), in: m), HLSPlanner.select(.automatic, in: m))
            }
        }
        XCTAssertGreaterThan(parsed, 100, "enough of them are accepted to exercise what follows")
        let absurd = try master(lines("#EXT-X-STREAM-INF:BANDWIDTH=9223372036854775807", "v.m3u8"))
        let video = try media(lines("#EXT-X-TARGETDURATION:10", "#EXTINF:1000000000,", "a.ts", "#EXT-X-ENDLIST"))
        XCTAssertNil(try HLSPlanner.plan(variant: absurd.variants[0], video: video).get().estimatedBytes)
    }
}

final class VerdictTests: XCTestCase {
    private func verdict(_ tags: String...) throws -> StreamVerdict {
        StreamVerdict.of(try media((["#EXTM3U", "#EXT-X-TARGETDURATION:10"] + tags + ["#EXTINF:10,", "a.ts", "#EXT-X-ENDLIST"])
            .joined(separator: "\n")))
    }

    func testDRMAndOtherEncryptionAreRefused() throws {
        XCTAssertEqual(try verdict("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\""),
                       .protected("FairPlay DRM"))
        XCTAssertEqual(try verdict("#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI=\"data:x\",KEYFORMAT=\"urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed\""),
                       .protected("Widevine DRM"))
        XCTAssertEqual(try verdict("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"k\""), .protected("SAMPLE-AES encryption"))
        XCTAssertEqual(try verdict("#EXT-X-KEY:METHOD=AES-128,URI=\"skd://x\""), .protected("an unsupported kind of encryption"))
    }

    func testAPlainKeyNextToADRMKeyIsEnough() throws {
        XCTAssertEqual(try verdict("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\"",
                                   "#EXT-X-KEY:METHOD=AES-128,URI=\"k\""), .vod)
    }

    func testOtherReasons() throws {
        XCTAssertEqual(try verdict("#EXT-X-I-FRAMES-ONLY"), .unsupported("it only holds preview pictures"))
        XCTAssertEqual(try verdict("#EXT-X-GAP"), .unsupported("parts of it are missing on the server"))
        XCTAssertEqual(StreamVerdict.of(try media(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-PLAYLIST-TYPE:VOD", "#EXTINF:1,", "a.ts"))), .vod)
        XCTAssertEqual(StreamVerdict.of(try media(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-PLAYLIST-TYPE:EVENT", "#EXTINF:1,", "a.ts"))), .live)
        XCTAssertEqual(StreamVerdict.of(try media(lines("#EXT-X-TARGETDURATION:10", "#EXT-X-ENDLIST"))), .unsupported("it lists no segments"))
    }

    func testAMasterThatOnlyAnnouncesDRMKeys() throws {
        let m = try master(lines("#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI=\"skd://x\",KEYFORMAT=\"com.apple.streamingkeydelivery\"",
                                 "#EXT-X-STREAM-INF:BANDWIDTH=1", "v.m3u8"))
        XCTAssertEqual(StreamVerdict.of(m), .protected("FairPlay DRM"))
    }

    func testDetection() {
        XCTAssertTrue(HLSDetector.looksLikePlaylist(url: URL(string: "https://x.example/a/index.M3U8")!))
        XCTAssertTrue(HLSDetector.looksLikePlaylist(url: URL(string: "https://x.example/play?format=m3u8")!))
        XCTAssertFalse(HLSDetector.looksLikePlaylist(url: URL(string: "https://x.example/movie.mp4")!))
        XCTAssertTrue(HLSDetector.isPlaylist(contentType: "Application/x-mpegURL; charset=utf-8"))
        XCTAssertFalse(HLSDetector.isPlaylist(contentType: "video/mp4"))
        XCTAssertTrue(HLSDetector.isPlaylist(start: Data("\u{FEFF}#EXTM3U\n".utf8)))
        XCTAssertFalse(HLSDetector.isPlaylist(start: Data("<html>".utf8)))
    }
}

final class PlannerTests: XCTestCase {
    private let masterText = lines(
        "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"s\",NAME=\"English\",URI=\"s/en.m3u8\"",
        "#EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=3840x2160,CODECS=\"vp09.00.50.08,mp4a.40.2\"", "2160.m3u8",
        "#EXT-X-STREAM-INF:BANDWIDTH=5000000,AVERAGE-BANDWIDTH=4000000,RESOLUTION=1920x1080,CODECS=\"avc1.640028,mp4a.40.2\",SUBTITLES=\"s\"", "1080.m3u8",
        "#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,CODECS=\"avc1.4d401f,mp4a.40.2\"", "720.m3u8",
        "#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360", "360.m3u8")

    func testQualityChoices() throws {
        let m = try master(masterText)
        func name(_ choice: QualityChoice) -> String? { HLSPlanner.select(choice, in: m)?.url.lastPathComponent }
        XCTAssertEqual(name(.automatic), "1080.m3u8", "the best one that fits into an MP4 without re-encoding")
        XCTAssertEqual(name(.highest), "2160.m3u8")
        XCTAssertEqual(name(.lowest), "360.m3u8")
        XCTAssertEqual(name(.height(720)), "720.m3u8")
        XCTAssertEqual(name(.height(900)), "1080.m3u8", "between 720 and 1080 the better one")
        XCTAssertEqual(name(.height(100)), "360.m3u8")
        XCTAssertEqual(HLSPlanner.subtitles(for: HLSPlanner.select(.automatic, in: m)!, in: m).map(\.name), ["English"])
    }

    func testAPlanAddsUpItsTracks() throws {
        let m = try master(masterText)
        let variant = HLSPlanner.select(.automatic, in: m)!
        let video = try media(short())
        let track = HLSPlanner.subtitles(for: variant, in: m)[0]
        let plan = try HLSPlanner.plan(variant: variant, video: video, subtitles: [(track, video)]).get()
        XCTAssertEqual(plan.duration, 10)
        XCTAssertEqual(plan.segmentCount, 2)
        XCTAssertEqual(plan.estimatedBytes, 5_000_000)
        XCTAssertNil(try HLSPlanner.plan(variant: nil, video: video).get().estimatedBytes)
    }

    func testAnUnusableSoundTrackRefusesTheStreamButSubtitlesAreJustLeftOut() throws {
        let good = try media(short())
        let locked = try media(short("#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"k\""))
        let track = Rendition(type: .audio, groupID: "a", name: "x", language: nil, url: nil,
                              isDefault: true, autoselect: true, forced: false, channels: nil)
        XCTAssertEqual(HLSPlanner.plan(variant: nil, video: good, audio: (track, locked)),
                       .failure(.protected("SAMPLE-AES encryption")))
        XCTAssertEqual(try HLSPlanner.plan(variant: nil, video: good, subtitles: [(track, locked)]).get().subtitles, [])
    }
}
