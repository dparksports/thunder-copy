// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ThunderCopy",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "thundercopy", targets: ["ThunderCopyCLI"]),
        .executable(name: "ThunderCopyApp", targets: ["ThunderCopyApp"]),
        .library(name: "ThunderCopyCore", targets: ["ThunderCopyCore"]),
    ],
    targets: [
        .target(
            name: "ThunderCopyCore",
            path: "Sources/ThunderCopyCore"
        ),
        .executableTarget(
            name: "ThunderCopyCLI",
            dependencies: ["ThunderCopyCore"],
            path: "Sources/ThunderCopyCLI"
        ),
        .executableTarget(
            name: "ThunderCopyApp",
            dependencies: ["ThunderCopyCore"],
            path: "Sources/ThunderCopyApp"
        ),
        .testTarget(
            name: "ThunderCopyCoreTests",
            dependencies: ["ThunderCopyCore"],
            path: "Tests/ThunderCopyCoreTests"
        ),
    ]
)
