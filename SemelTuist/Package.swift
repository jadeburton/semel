// swift-tools-version: 5.9
import PackageDescription

// Tuist projects as nodes: a `Project.swift` read by Semel itself — compiled against
// Tuist's ProjectDescription and run in the Swift driver's immediate mode — and turned into
// a formula the way `SwiftFormulaConverter` turns a `Package.swift` into one. No Tuist
// binary runs (docs/superpowers/specs/2026-12-11-semel-tuist-manifests-design.md).
//
// Depends on SemelNodeKit and *not* on the engine, for the reason every toolchain package
// does; and on SemelApple, whose Apple target layer turns the targets it reads into
// formula text, as it does an Xcode project's (decision 1 of the Tuist design). Not on
// SemelSwift: the formula names its nodes, which the registry resolves when the formula is
// read, as SemelApple names SemelSwift's.
let package = Package(
    name: "SemelTuist",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "SemelTuist", targets: ["SemelTuist"]),
        .library(name: "SemelTuistDescription", targets: ["SemelTuistDescription"]),
    ],
    dependencies: [
        .package(path: "../SemelNodeKit"),
        .package(path: "../SemelDatabaseModels"),
        .package(path: "../SemelApple"),
    ],
    targets: [
        .target(
            name: "SemelTuist",
            dependencies: [
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelDatabaseModels", package: "SemelDatabaseModels"),
                .product(name: "SemelApple", package: "SemelApple"),
            ],
            path: "Sources/SemelTuist"
        ),
        // Tuist's ProjectDescription sources, vendored from a pinned release and shipped as
        // a resource, never compiled into Semel: `semel-swift prepare` copies them into a
        // project, where the graph compiles them for the Mac the manifests run on.
        .target(
            name: "SemelTuistDescription",
            path: "Vendored/SemelTuistDescription",
            resources: [.copy("ProjectDescription")]
        ),
        .testTarget(
            name: "SemelTuistTests",
            dependencies: ["SemelTuist", "SemelTuistDescription",
                           .product(name: "SemelDatabaseModels", package: "SemelDatabaseModels"),
                           .product(name: "SemelApple", package: "SemelApple")],
            path: "Tests"
        ),
    ]
)
