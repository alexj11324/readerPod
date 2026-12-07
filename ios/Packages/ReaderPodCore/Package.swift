// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ReaderPodCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "ReaderPodCore", targets: ["ReaderPodCore"]),
        .library(name: "ReaderPodShaders", targets: ["ReaderPodShaders"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(
            name: "ReaderPodCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift")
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
