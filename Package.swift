// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "KEXTPair",
    platforms: [
        .macOS(.v12)
    ],
    products: [
        .executable(name: "KEXTPair", targets: ["KEXTPair"])
    ],
    targets: [
        .target(name: "KEXTPairCore"),
        .executableTarget(
            name: "KEXTPair",
            dependencies: ["KEXTPairCore"],
            // scripts/build-app.sh copies these into the app bundle.
            exclude: ["Resources"]
        ),
        .testTarget(
            name: "KEXTPairCoreTests",
            dependencies: ["KEXTPairCore"]
        ),
        .testTarget(
            name: "KEXTPairTests",
            dependencies: ["KEXTPair"]
        )
    ]
)
