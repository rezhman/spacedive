// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Spacedive",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "OpenAI"),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.2.0"),
    ],
    targets: [
        .executableTarget(name: "Spacedive", dependencies: [
            .product(name: "OpenAI", package: "OpenAI"),
            .product(name: "WhisperKit", package: "argmax-oss-swift"),
        ], path: "Sources/Spacedive"),
        .testTarget(name: "SpacediveTests", dependencies: ["Spacedive"], path: "Tests"),
    ]
)
