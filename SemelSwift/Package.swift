// swift-tools-version: 5.9
import PackageDescription

// The Swift toolchain as nodes.
//
// Depends on SemelNodeKit and *not* on the engine. That absent dependency is the point of
// the split: this package cannot reach the graph even by accident, so the engine stays
// agnostic by construction rather than by discipline.
let package = Package(
    name: "SemelSwift",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "SemelSwift", targets: ["SemelSwift"]),
    ],
    dependencies: [
        .package(path: "../SemelNodeKit"),
        .package(path: "../SemelDatabaseModels"),
    ],
    targets: [
        .target(
            name: "SemelSwift",
            dependencies: [
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelDatabaseModels", package: "SemelDatabaseModels"),
                "SemelCIndexStore",
            ],
            path: "Sources/SemelSwift"
        ),
        // The subset of libIndexStore's C interface the compiler reads a call graph through,
        // and its loader (B-172): the toolchain ships the library and not its header.
        .target(
            name: "SemelCIndexStore",
            path: "Sources/SemelCIndexStore"
        ),
        .testTarget(
            name: "SemelSwiftTests",
            dependencies: ["SemelSwift"],
            path: "Tests"
        ),
    ]
)
