// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ag-cu-mcp",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "CuCore",
            targets: ["CuCore"]
        ),
        .executable(
            name: "ag-cu-mcp",
            targets: ["ag-cu-mcp"]
        ),
    ],
    targets: [
        .target(
            name: "CuCore",
            path: "Sources/CuCore",
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreImage"),
            ]
        ),
        .executableTarget(
            name: "ag-cu-mcp",
            dependencies: ["CuCore"],
            path: "Sources/ag-cu-mcp"
        ),
        .executableTarget(
            name: "ag-cu-tests",
            dependencies: ["CuCore"],
            path: "Sources/ag-cu-tests"
        ),
    ]
)
