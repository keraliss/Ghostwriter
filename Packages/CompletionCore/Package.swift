// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CompletionCore",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "CompletionCore",
            targets: ["CompletionCore"]
        )
    ],
    targets: [
        .target(
            name: "CompletionCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CompletionCoreTests",
            dependencies: ["CompletionCore"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
