// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ReaderPodCore",
    defaultLocalization: "en",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "ReaderPodCore", targets: ["ReaderPodCore"]),
        .library(name: "ReaderPodShaders", targets: ["ReaderPodShaders"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.7.3")
    ],
    targets: [
        .target(
            name: "ReaderPodCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Markdown", package: "swift-markdown")
            ],
            resources: [
                .process("Resources")
            ]
        ),
        .target(
            name: "ReaderPodShaders",
            resources: [
                .process("Dithering.metal")
            ]
        ),
        .testTarget(
            name: "ReaderPodCoreTests",
            dependencies: ["ReaderPodCore"]
        )
    ]
)
