// swift-tools-version: 5.9
import PackageDescription

// The node-authoring API: what a node programs against, and nothing more.
//
// It deliberately does not depend on the engine. That absent dependency is what lets a
// toolchain package (SemelSwift, SemelClang) be written without being able to refer to the
// graph at all — agnosticism as a compiler guarantee rather than as discipline.
let package = Package(
    name: "SemelNodeKit",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "SemelNodeKit", targets: ["SemelNodeKit"]),
        // What a confined tool runs under in place of `sandbox-exec` (`ShippedBinary`).
        // Built beside the executables of whatever package depends on it — `semelserv` —
        // and beside this package's own test bundle, where the runner's tests find it.
        .executable(name: "semel-confine", targets: ["semel-confine"]),
    ],
    dependencies: [
        .package(path: "../SemelDatabaseModels"),
    ],
    targets: [
        .target(
            name: "SemelNodeKit",
            dependencies: [
                .product(name: "SemelDatabaseModels", package: "SemelDatabaseModels"),
            ],
            path: "Sources/SemelNodeKit"
        ),
        .executableTarget(
            name: "semel-confine",
            path: "Sources/semel-confine"
        ),
        .testTarget(
            name: "SemelNodeKitTests",
            // The launcher is built beside the test bundle, where the confined runs find it.
            dependencies: ["SemelNodeKit", "semel-confine"],
            path: "Tests"
        ),
    ]
)
