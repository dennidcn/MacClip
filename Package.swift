// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacClip",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MacClipCore", targets: ["MacClipCore"]),
        .executable(name: "MacClip", targets: ["MacClip"])
    ],
    targets: [
        .target(
            name: "MacClipCore",
            path: "Sources/MacClip",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "MacClip",
            dependencies: ["MacClipCore"],
            path: "Sources/MacClipApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "MacClipTests",
            dependencies: ["MacClipCore"],
            path: "Tests/MacClipTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
