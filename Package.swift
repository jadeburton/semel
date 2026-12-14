// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "semel",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "semel", targets: ["semel"]),
        .executable(name: "semel-swift", targets: ["semel-swift"]),
        .executable(name: "semel-clang", targets: ["semel-clang"]),
        // The binary is `semelserv`; the target is `semel-server`, and the library it links
        // is `SemelServer`, not `SemelServ`. No target may be a case variant of any product
        // name: SwiftPM names build directories after targets, but Xcode names an
        // executable's after its product, so `SemelServ.build` and `semelserv.build` are one
        // directory on a case-insensitive volume and the two builds corrupt each other.
        .executable(name: "semelserv", targets: ["semel-server"]),
        .executable(name: "semel-watch", targets: ["semel-watch"]),
        .executable(name: "semel-monitor", targets: ["semel-monitor"]),
        .executable(name: "semel-cache", targets: ["semel-cache"]),
        // Inserted into the test runs TestBundleRunner starts; built beside the executables
        // as `libSemelTestConditions.dylib`, and linked by nothing.
        .library(name: "SemelTestConditions", type: .dynamic, targets: ["SemelTestConditions"]),
    ],
    dependencies: [
        .package(path: "SemelCache"),
        .package(path: "SemelCore"),
        .package(path: "SemelNodeKit"),
        .package(path: "SemelProtocol"),
        .package(path: "SemelSwift"),
        .package(path: "SemelClang"),
        .package(path: "SemelRust"),
        .package(path: "SemelApple"),
        .package(path: "SemelTuist"),
        .package(path: "SemelExamples"),
    ],
    targets: [
        // The command interpreter lives in a library rather than the executable so it can
        // be imported by tests — an executable target with top-level code in main.swift
        // cannot be. It sees the wire protocol and the node kit, never the engine: that
        // is what lets it become a separate process later without changing.
        .target(
            name: "SemelCLI",
            dependencies: [
                .product(name: "SemelCache", package: "SemelCache"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
                "SemelTransport",
            ],
            path: "semel/CommandInterpreter"
        ),
        // The server half: owns the engine behind one request handler, and answers each
        // client through the transport's listener with a session of its own. What a request
        // means is here; how it travels is the transport's.
        .target(
            name: "SemelServer",
            dependencies: [
                .product(name: "SemelCore", package: "SemelCore"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
                "SemelCacheClient",
                "SemelTransport",
            ],
            path: "semel/Server"
        ),
        // An engine's way to a shared cache (B-153): `SemelCache`'s `RemoteCache` over the
        // transport's TCP connection. Its own target because the cache cannot link the
        // transport — the protocol links the cache for `CacheKey`, and the transport links
        // the protocol — so the conformance that speaks frames sits above all three, and
        // the engine's server installs it into an engine that never sees a frame.
        .target(
            name: "SemelCacheClient",
            dependencies: [
                .product(name: "SemelCache", package: "SemelCache"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
                "SemelTransport",
            ],
            path: "semel/CacheClient"
        ),
        // Frames over a socket, a Unix-domain one or TCP: the connection every client uses,
        // with correlation, streamed replies and pipelining, and the listener every server
        // uses, with one connection per client. One implementation of the wire for the
        // prompt, the watcher, the monitor, the engine's server and a cache's. It is not part
        // of SemelProtocol because the protocol package stays transport-free, and it knows
        // `Request` and `Response` but not what a server does with them.
        .target(
            name: "SemelTransport",
            dependencies: [
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel/Transport"
        ),
        // What a test needs to run one of this package's executables as a subprocess:
        // where the binary is, a launch that captures output without blocking, a stop
        // with a timeout, and the wait for a socket file. A library rather than a test
        // target because two test targets cannot share a source file, and Foundation
        // only, so it never pulls XCTest into a product.
        .target(
            name: "SemelTestSupport",
            path: "semel/TestSupport"
        ),
        .testTarget(
            name: "SemelTransportTests",
            dependencies: [
                "SemelTransport",
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel/TransportTests"
        ),
        .executableTarget(
            name: "semel",
            dependencies: [
                "SemelCLI",
                "SemelTransport",
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel",
            // `sources:` already limits the target to one file; `exclude:` is what stops
            // SwiftPM reporting the sibling directories — every one of which is another
            // target's `path:` — as fifty-one unhandled files on every plan.
            exclude: [
                "CacheClient",
                "CommandInterpreter",
                "Server",
                "ServerTests",
                "TestSupport",
                "Tests",
                "Transport",
                "TransportTests",
            ],
            sources: ["main.swift"]
        ),
        // The server: the engine behind a Unix-domain socket. The composition root for the
        // toolchains and the engine lives here now; `semel` is a client.
        .executableTarget(
            name: "semel-server",
            dependencies: [
                "SemelServer",
                "SemelTransport",
                .product(name: "SemelCore", package: "SemelCore"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
                .product(name: "SemelSwift", package: "SemelSwift"),
                .product(name: "SemelClang", package: "SemelClang"),
                .product(name: "SemelApple", package: "SemelApple"),
                .product(name: "SemelRust", package: "SemelRust"),
                .product(name: "SemelTuist", package: "SemelTuist"),
                .product(name: "SemelExamples", package: "SemelExamples"),
                // Not linked: an executable product is built beside `semelserv`, where a
                // confined tool's runner finds it (`ShippedBinary`).
                .product(name: "semel-confine", package: "SemelNodeKit"),
                // The same for the module scanner a clang preprocess runs (#276).
                .product(name: "semel-clang-scan", package: "SemelClang"),
            ],
            path: "semel-server",
            sources: ["main.swift"]
        ),
        // The library a test run is inserted with, to fix its locale and move its clock
        // (B-172): a product of this package, so it is built beside `semelserv` without
        // anything linking it. A dependency on a library product links it, which would put
        // its constructor and its clock in every process that has it.
        .target(
            name: "SemelTestConditions",
            path: "test-conditions",
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("Security")]
        ),
        // The Swift conversion tool, outside the engine. `prepare` copies the roots'
        // resolved dependencies into `<folder>/Dependencies/<name>` so every file a build
        // needs is inside the input file system, found by one rule, and derives the formula
        // and config for the tree. It depends on the toolchain packages, not on
        // the engine: the config it writes is what their nodes will read, so it asks them
        // which namespaces and SDK facts those are. The work lives in a library so it can
        // be tested.
        .target(
            name: "SemelSwiftTool",
            dependencies: [
                "SemelMachineFile",
                .product(name: "SemelSwift", package: "SemelSwift"),
                .product(name: "SemelClang", package: "SemelClang"),
                .product(name: "SemelApple", package: "SemelApple"),
                .product(name: "SemelRust", package: "SemelRust"),
                .product(name: "SemelTuist", package: "SemelTuist"),
                .product(name: "SemelTuistDescription", package: "SemelTuist"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-swift/Library"
        ),
        .executableTarget(
            name: "semel-swift",
            dependencies: ["SemelSwiftTool"],
            path: "semel-swift",
            exclude: ["Library"],
            sources: ["main.swift"]
        ),
        // The machine's half of a configuration, `semel.machine.config`, written outside
        // Semel by each toolchain's own tool (B-119): one writer, knowing no toolchain —
        // the tool registers the toolchains it serves and names the namespaces to write.
        .target(
            name: "SemelMachineFile",
            dependencies: [
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "machine-file"
        ),
        // The C and C++ counterpart of semel-swift (B-119): writes the machine file for the
        // clang tools. The work lives in a library so it can be tested.
        .target(
            name: "SemelClangTool",
            dependencies: [
                "SemelMachineFile",
                .product(name: "SemelClang", package: "SemelClang"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
            ],
            path: "semel-clang/Library"
        ),
        .executableTarget(
            name: "semel-clang",
            dependencies: ["SemelClangTool"],
            path: "semel-clang",
            exclude: ["Library"],
            sources: ["main.swift"]
        ),
        // The file watcher's library (B-126): the filter, the coalescer, the batch planner,
        // the stream protocol and the loop, which drives a `CommandInterpreter` as a person
        // drives the prompt. It sees the CLI and the node kit's lister, never the engine.
        .target(
            name: "SemelWatch",
            dependencies: [
                "SemelCLI",
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-watch/Sources/SemelWatch"
        ),
        // The watcher itself: its arguments, its signals and the FSEvents adapter, the one
        // conformance of the library's stream protocol that touches a disk.
        .executableTarget(
            name: "semel-watch",
            dependencies: [
                "SemelWatch",
                "SemelCLI",
                "SemelTransport",
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-watch",
            exclude: ["Sources", "Tests"],
            sources: ["main.swift", "FSEventsStream.swift"]
        ),
        // The library's tests, the loop among them over an in-process server.
        .testTarget(
            name: "SemelWatchTests",
            dependencies: [
                "SemelWatch",
                "SemelCLI",
                "SemelServer",
                .product(name: "SemelCore", package: "SemelCore"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-watch/Tests"
        ),
        // The monitor's model (B-150): the planner that turns events into cards, the card's
        // words, the clock, and the subscription that reopens itself. No AppKit, so all of
        // it is tested without a screen.
        .target(
            name: "SemelMonitor",
            dependencies: [
                "SemelCLI",
                "SemelTransport",
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-monitor/Sources/SemelMonitor"
        ),
        // The monitor itself: its arguments, `--print`, and the AppKit shell — the status
        // item and the panels — which only draws what the planner decided.
        .executableTarget(
            name: "semel-monitor",
            dependencies: [
                "SemelMonitor",
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
            ],
            path: "semel-monitor",
            exclude: ["Sources", "Tests"],
            sources: ["main.swift", "App"]
        ),
        // The model without a screen, and the products window's listing and export over an
        // in-process server, against what `ls` and `export` do on the same graph.
        .testTarget(
            name: "SemelMonitorTests",
            dependencies: [
                "SemelMonitor",
                "SemelCLI",
                "SemelServer",
                "SemelTransport",
                .product(name: "SemelCore", package: "SemelCore"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-monitor/Tests"
        ),
        // The shared cache (B-153): its store — an index in memory over the cache's tables
        // and the node kit's object store — its handlers, its settings and its commands. It
        // links the shared libraries and never the engine (AGENTS.md); a test holds it to
        // that from this file.
        .target(
            name: "SemelCacheServer",
            dependencies: [
                "SemelTransport",
                .product(name: "SemelCache", package: "SemelCache"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-cache/Sources/SemelCacheServer"
        ),
        .executableTarget(
            name: "semel-cache",
            dependencies: [
                "SemelCacheServer",
            ],
            path: "semel-cache",
            exclude: ["Sources", "Tests"],
            sources: ["main.swift"]
        ),
        .testTarget(
            name: "SemelCacheServerTests",
            dependencies: [
                "SemelCacheClient",
                "SemelCacheServer",
                "SemelTestSupport",
                "SemelTransport",
                "semel-cache",
                .product(name: "SemelCache", package: "SemelCache"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel-cache/Tests"
        ),
        .testTarget(
            name: "SemelServerTests",
            dependencies: [
                "SemelServer",
                "SemelCLI",
                "SemelTransport",
                "SemelTestSupport",
                "semel-server",
                .product(name: "SemelCache", package: "SemelCache"),
                .product(name: "SemelCore", package: "SemelCore"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
            ],
            path: "semel/ServerTests"
        ),
        // The only place a test can see the converter and the engine at once. SemelSwift
        // deliberately does not depend on SemelCore, so nothing inside it can check that
        // the formula it emits is *complete* — only that it parses. This target can. It
        // also runs the plugins over a real engine through InProcessConnection.
        .testTarget(
            name: "SemelCLITests",
            dependencies: [
                "SemelCLI",
                "SemelServer",
                "SemelSwiftTool",
                "SemelClangTool",
                "SemelMachineFile",
                "SemelTransport",
                .product(name: "SemelCache", package: "SemelCache"),
                .product(name: "SemelCore", package: "SemelCore"),
                .product(name: "SemelNodeKit", package: "SemelNodeKit"),
                .product(name: "SemelProtocol", package: "SemelProtocol"),
                .product(name: "SemelSwift", package: "SemelSwift"),
                .product(name: "SemelClang", package: "SemelClang"),
                .product(name: "SemelApple", package: "SemelApple"),
            ],
            path: "semel/Tests"
        ),
        // Real projects through the binaries together: the fixtures under
        // EndToEnd/Fixtures on every run, pinned external projects on opt-in
        // (SEMEL_E2E_EXTERNAL=1), and one fixture watched by semel-watch over a real
        // FSEvents stream. Depending on the executable targets is what makes
        // `swift test` build them beside the test bundle, where the harness finds them.
        .testTarget(
            name: "SemelEndToEndTests",
            dependencies: [
                "SemelTestSupport",
                "semel",
                "semel-server",
                "semel-swift",
                "semel-clang",
                "semel-watch",
                "semel-monitor",
                "semel-cache",
            ],
            path: "EndToEnd/Tests"
        ),
    ]
)
