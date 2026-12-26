// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "TaskbarPreview",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "TaskbarPreview", targets: ["TaskbarPreview"])
    ],
    targets: [
        .executableTarget(
            name: "TaskbarPreview",
            path: "Sources/TaskbarPreview",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-platform_version", "-Xlinker", "macos", "-Xlinker", "26.0", "-Xlinker", "27.3"]),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOSurface"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .testTarget(name: "TaskbarPreviewTests", dependencies: ["TaskbarPreview"])
    ]
)
