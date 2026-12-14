// swift-tools-version: 5.9
import PackageDescription

// A chain of clang modules, A → B → C (#276): A's and B's headers `@import` the module below,
// and C is plain C at the bottom. The app's Swift exposes A's class in its Objective-C
// interface, so the `ModuleChainApp-Swift.h` the app's Objective-C imports reaches all
// three and Foundation's closure, as a large app's generated header reaches its packages.
let package = Package(
    name: "Chain",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Chain", targets: ["A"]),
    ],
    targets: [
        .target(name: "A", dependencies: ["B"]),
        .target(name: "B", dependencies: ["C"]),
        .target(name: "C"),
    ]
)
