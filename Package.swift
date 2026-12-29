// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Arvello",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Arvello", targets: ["Arvello"])
    ],
    targets: [
        .executableTarget(
            name: "Arvello",
            path: "Sources/Arvello",
            resources: [.process("Resources/PullRequestIcons")]
        ),
        .testTarget(
            name: "ArvelloTests",
            dependencies: ["Arvello"]
        )
    ]
)
