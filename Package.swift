// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MarkPeak",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "MarkPeak", path: "Sources/MarkPeak"),
        .testTarget(name: "MarkPeakTests", dependencies: ["MarkPeak"]),
    ]
)
