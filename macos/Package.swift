// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AssetCrate",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AssetCrate", targets: ["AssetCrate"]),
        .executable(name: "assetcrate-library", targets: ["AssetCrateCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "6.29.3"),
        .package(url: "https://github.com/warrenm/GLTFKit2.git", exact: "0.5.15"),
    ],
    targets: [
        .target(name: "AssetCrateCore", dependencies: [
            .product(name: "GRDB", package: "GRDB.swift"), .product(name: "GLTFKit2", package: "GLTFKit2"),
        ]),
        .executableTarget(name: "AssetCrate", dependencies: ["AssetCrateCore"]),
        .executableTarget(name: "AssetCrateCLI", dependencies: ["AssetCrateCore"]),
        .testTarget(name: "AssetCrateCoreTests", dependencies: [
            "AssetCrateCore", .product(name: "GRDB", package: "GRDB.swift"),
        ], resources: [.copy("Fixtures")]),
    ]
)
