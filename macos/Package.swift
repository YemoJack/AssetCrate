// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AssetCrate",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "AssetCrate", targets: ["AssetCrate"])],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "6.29.3"),
    ],
    targets: [
        .target(name: "AssetCrateCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        .executableTarget(name: "AssetCrate", dependencies: ["AssetCrateCore"]),
        .testTarget(name: "AssetCrateCoreTests", dependencies: [
            "AssetCrateCore", .product(name: "GRDB", package: "GRDB.swift"),
        ]),
    ]
)
