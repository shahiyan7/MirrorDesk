// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MirrorDesk",
    platforms: [.macOS(.v14)],
    targets: [
        // Transport, protocol and video assembly. No UI, fully testable.
        .target(name: "MirrorCore"),
        // The app.
        .executableTarget(name: "MirrorDesk", dependencies: ["MirrorCore"]),
        // Headless diagnostics: connects, decodes, reports fps, saves a frame.
        .executableTarget(name: "mirrorprobe", dependencies: ["MirrorCore"]),
        .testTarget(name: "MirrorCoreTests", dependencies: ["MirrorCore"]),
    ]
)
