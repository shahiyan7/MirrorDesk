// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MirrorDesk",
    platforms: [.macOS(.v14)],
    targets: [
        // FairPlay key exchange for AirPlay mirroring (reverse-engineered, GPL-3.0; see its LICENSE.md).
        .target(name: "PlayFair", exclude: ["LICENSE.md"], cSettings: [.unsafeFlags(["-w"])]),
        // Transport, protocols and video assembly. No UI, fully testable.
        .target(name: "MirrorCore", dependencies: ["PlayFair"]),
        // The app.
        .executableTarget(name: "MirrorDesk", dependencies: ["MirrorCore"]),
        // Headless diagnostics: connects, decodes, reports fps, saves a frame.
        .executableTarget(name: "mirrorprobe", dependencies: ["MirrorCore"]),
        .testTarget(name: "MirrorCoreTests", dependencies: ["MirrorCore"]),
    ]
)
