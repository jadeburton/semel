// swift-tools-version: 5.9
import PackageDescription

// The Rust toolchain as nodes: cargo building a crate's library, and the bindings UniFFI
// generates for it (B-172).
//
// Depends on SemelNodeKit and *not* on the engine, for the same reason SemelClang does:
// the absent dependency is what keeps the engine from acquiring knowledge of a toolchain
// by accident.
let package = Package(
    name: "SemelRust",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "SemelRust", targets: ["SemelRust"]),
    ],
    dependencies: [
        .package(path: "../SemelNodeKit"),
        .package(path: "../SemelDatabaseModels"),
    ],
    targets: [
        .target(
            name: "SemelRust",
            dependencies: [
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelDatabaseModels", package: "SemelDatabaseModels"),
            ],
            path: "Sources/SemelRust"
        ),
        .testTarget(
            name: "SemelRustTests",
            dependencies: ["SemelRust"],
            path: "Tests"
        ),
    ]
)
