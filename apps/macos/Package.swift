// swift-tools-version: 5.10
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let ffiStaticLib = packageDir
    .appendingPathComponent("Vendor/libpinclip_ffi.a")
    .path

let package = Package(
    name: "PinClipMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "PinClipMac", targets: ["PinClipMac"])
    ],
    targets: [
        .target(
            name: "CPinClipFFI",
            path: "Sources/CPinClipFFI",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "PinClipMac",
            dependencies: ["CPinClipFFI"],
            path: "Sources/PinClipMac",
            linkerSettings: [
                .unsafeFlags([
                    ffiStaticLib,
                    "-Xlinker", "-dead_strip"
                ]),
                .linkedLibrary("iconv"),
                .linkedLibrary("z"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("Vision"),
                .linkedFramework("VisionKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .testTarget(
            name: "PinClipMacTests",
            dependencies: ["PinClipMac"]
        )
    ]
)
