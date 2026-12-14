// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Framelock",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Framelock", targets: ["Framelock"])
    ],
    targets: [
        .executableTarget(
            name: "Framelock",
            path: "Sources/Framelock",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Carbon"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
