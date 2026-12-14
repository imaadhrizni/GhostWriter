// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GhostWriter",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        // On-device Whisper (Core ML) — the middle transcription tier between Groq and Apple.
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift", exact: "1.1.1")
    ],
    targets: [
        .executableTarget(
            name: "GhostWriter",
            dependencies: [.product(name: "WhisperKit", package: "argmax-oss-swift")],
            path: "Sources"
        ),
        .testTarget(
            name: "GhostWriterTests",
            dependencies: ["GhostWriter"],
            path: "Tests/GhostWriterTests"
        )
    ]
)
