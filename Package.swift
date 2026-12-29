// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Tarmac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "TarmacCore", targets: ["TarmacCore"]),
        .executable(name: "Tarmac", targets: ["TarmacApp"])
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", from: "1.5.2")
    ],
    targets: [
        .target(
            name: "TarmacCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift")
            ]
        ),
        .executableTarget(
            name: "TarmacApp",
            dependencies: [
                "TarmacCore",
                .product(name: "GhosttyKit", package: "libghostty-spm"),
                .product(name: "GhosttyTerminal", package: "libghostty-spm")
            ]
        ),
        .testTarget(
            name: "TarmacCoreTests",
            dependencies: ["TarmacCore"]
        ),
        .testTarget(
            name: "TarmacAppTests",
            dependencies: ["TarmacApp"]
        )
    ]
)
