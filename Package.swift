// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "KEXTPair",
    platforms: [
        .macOS(.v12)
    ],
    products: [
        .executable(name: "KEXTPair", targets: ["KEXTPair"]),
        // Renamed to `kextpair` when packaged: on a case-insensitive volume
        // that name would collide with the app's own executable in .build.
        .executable(name: "kextpair-cli", targets: ["KEXTPairCLI"])
    ],
    targets: [
        .target(name: "KEXTPairCore"),
        .target(name: "KEXTPairKit", dependencies: ["KEXTPairCore"]),
        .executableTarget(
            name: "KEXTPair",
            dependencies: ["KEXTPairKit"],
            // scripts/build-app.sh copies these into the app bundle.
            exclude: ["Resources"]
        ),
        .executableTarget(name: "KEXTPairCLI", dependencies: ["KEXTPairKit"]),
        .testTarget(name: "KEXTPairCoreTests", dependencies: ["KEXTPairCore"]),
        .testTarget(name: "KEXTPairKitTests", dependencies: ["KEXTPairKit"]),
        .testTarget(name: "KEXTPairTests", dependencies: ["KEXTPair", "KEXTPairKit"]),
        .testTarget(name: "KEXTPairCLITests", dependencies: ["KEXTPairCLI", "KEXTPairKit"])
    ]
)
