// swift-tools-version:5.9
import PackageDescription

// HLS (M3U8) downloading, one target per responsibility so that the compiler keeps them apart
// (see Documentation/HLS_ARCHITECTURE.md). Step H1: reading playlists. No networking, files or decryption here.
let package = Package(
    name: "HLSDownloadCore",
    platforms: [.iOS("18.0"), .macOS("13.0")],
    products: [
        .library(name: "HLSDownloadCore", targets: ["HLSPlaylist"]),
    ],
    targets: [
        .target(name: "HLSPlaylist"),
        .testTarget(name: "HLSPlaylistTests", dependencies: ["HLSPlaylist"]),
    ]
)
