// swift-tools-version: 5.9
import PackageDescription

// The C/C++ toolchain as nodes.
//
// Depends on SemelNodeKit and *not* on the engine, for the same reason SemelSwift does:
// the absent dependency is what keeps the engine from acquiring knowledge of a toolchain
// by accident.
let package = Package(
    name: "SemelClang",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "SemelClang", targets: ["SemelClang"]),
        // What a module scan runs in its sandbox: clang's dependency scanner, loaded from
        // the toolchain's libclang (`ShippedBinary.clangScanner`, #276). Built beside the
        // executables of whatever package depends on it — `semelserv` — and beside this
        // package's own test bundle, where the scanner's tests find it.
        .executable(name: "semel-clang-scan", targets: ["semel-clang-scan"]),
    ],
    dependencies: [
        .package(path: "../SemelNodeKit"),
        .package(path: "../SemelDatabaseModels"),
    ],
    targets: [
        .target(
            name: "SemelClang",
            dependencies: [
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelDatabaseModels", package: "SemelDatabaseModels"),
            ],
            path: "Sources/SemelClang"
        ),
        .executableTarget(
            name: "semel-clang-scan",
            path: "Sources/semel-clang-scan"
        ),
        .testTarget(
            name: "SemelClangTests",
            // The scanner is built beside the test bundle, where a real scan finds it.
            dependencies: ["SemelClang", "semel-clang-scan"],
            path: "Tests"
        ),
    ]
)
