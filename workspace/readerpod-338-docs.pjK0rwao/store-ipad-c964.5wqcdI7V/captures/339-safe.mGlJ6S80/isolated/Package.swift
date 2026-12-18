// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "ExactFencedCodeCopyControl",
    targets: [.target(name: "ReaderPodCore"), .testTarget(name: "ReaderPodCoreTests", dependencies: ["ReaderPodCore"])])
