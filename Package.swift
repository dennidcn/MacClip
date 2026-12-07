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
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0")
    ],
    targets: [
        .target(
            name: "MacClipCore",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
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
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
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
