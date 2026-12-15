// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PinClipMac",
    platforms: [
        .macOS(.v14)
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
                    "-L../../target/release",
                    "-L../../target/debug",
                    "-lpinclip_ffi"
                ]),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("Vision"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Security")
            ]
        )
    ]
)
