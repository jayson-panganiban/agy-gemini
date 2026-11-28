// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AgyGemini",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "AgyGeminiCore", targets: ["AgyGeminiCore"]),
        .executable(name: "AgyGeminiDaemon", targets: ["AgyGeminiDaemon"]),
        .executable(name: "agy-gemini", targets: ["AgyGeminiMCP"]),
        .executable(name: "agy-gemini-tests", targets: ["AgyGeminiTests"]),
    ],
    targets: [
        .target(
            name: "AgyGeminiCore",
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "AgyGeminiDaemon",
            dependencies: ["AgyGeminiCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("UserNotifications"),
            ]
        ),
        .executableTarget(
            name: "AgyGeminiMCP",
            dependencies: ["AgyGeminiCore"]
        ),
        .executableTarget(
            name: "AgyGeminiTests",
            dependencies: ["AgyGeminiCore"]
        ),
    ]
)
