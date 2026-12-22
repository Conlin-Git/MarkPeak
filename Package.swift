// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "MarkPeak",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MarkPeakStyle", path: "Sources/MarkPeakStyle"),
        .executableTarget(name: "MarkPeak", dependencies: ["MarkPeakStyle"], path: "Sources/MarkPeak"),
        // 访达空格预览。系统从 NSExtensionMain 启动扩展
        .executableTarget(name: "MarkPeakQuickLook", dependencies: ["MarkPeakStyle"], path: "Sources/MarkPeakQuickLook",
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain",
                                                         "-Xlinker", "-application_extension"])]),
        .testTarget(name: "MarkPeakTests", dependencies: ["MarkPeak"]),
    ]
)
