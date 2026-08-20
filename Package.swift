// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "godot-screen-recorder",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "godot-screen-recorder",
            path: "Sources/godot-screen-recorder",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AppKit"),
            ]
        )
    ]
)
