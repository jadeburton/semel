//
//  LibraryBodyEditEndToEndTests.swift
//  SemelEndToEndTests
//
//  An edit inside a library function's body, through the real executables: an app target
//  that imports a library target, built, then the body of a library function edited. Only
//  the library compiles again and the app links again; the app's own compile is not run,
//  because the library's `.swiftmodule` is the same bytes. swiftc's emit-module job type-checks
//  a module with its non-inlinable bodies skipped and serializes no body it skipped, and the
//  compile keeps the sandbox's paths out of the module, so nothing a body holds reaches the
//  importer. An `@inlinable` body is part of the module, and an edit to one compiles the app
//  again: the guard that the module is the same only when the importer has nothing to learn.
//

import Foundation
import SemelTestSupport
import XCTest

final class LibraryBodyEditEndToEndTests: XCTestCase {

    private var home: URL?

    private func requireHome() throws -> URL {
        try XCTUnwrap(home)
    }

    private var socketPath: String {
        (home?.appendingPathComponent("semelserv.sock").path) ?? ""
    }

    private var environment: [String: String] {
        ["SEMEL_HOME": home?.path ?? "", "SEMEL_SOCKET": socketPath]
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(EndToEndRun.binariesAreBuilt, "the executables are not built")
        // Short, as the harness's roots are: a Unix socket path has 103 bytes.
        let home = URL(fileURLWithPath: "/tmp/semel-body/\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        self.home = home
    }

    /// The server this test started is stopped, and its home goes with it.
    override func tearDown() {
        if home != nil {
            _ = try? EndToEndRun.run("semel", arguments: ["stop"], environment: environment, timeout: 30, step: "stop")
        }
        if let home {
            try? FileManager.default.removeItem(at: home)
        }
        super.tearDown()
    }

    // MARK: - Tests

    func test_aBodyEditInALibraryCompilesTheLibraryAloneInAWholeModuleBuild() throws {
        try assertABodyEditCompilesTheLibraryAlone(configuration: [])
    }

    /// As the projects that compile a file at a time from their incremental state choose.
    func test_aBodyEditInALibraryCompilesTheLibraryAloneInAnIncrementalBuild() throws {
        try assertABodyEditCompilesTheLibraryAlone(configuration: ["swift.compiler.compilationMode=batch",
                                                                   "swift.compiler.incremental=true"])
    }

    func test_anInlinableBodyEditInALibraryCompilesTheAppAgain() throws {
        let tree = try buildFixture(configuration: [])

        try edit(tree, file: Self.geometrySource, replacing: "value * 2", with: "value * 3")
        let compiles = try compilesInLastSettle(tree: tree, step: "inlinable edit")

        XCTAssertEqual(compiles.computed.count, 2, "the library and the app, which inlines the body:\n\(compiles.report)")
        XCTAssertTrue(compiles.computed.contains { $0.contains("/Sources/Models/Geometry.swift") }, compiles.report)
    }

    // MARK: - Fixture

    private static let packageName    = "edits"
    private static let shapeSource    = "Sources/Models/Shape.swift"
    private static let geometrySource = "Sources/Models/Geometry.swift"

    /// Two body edits, the second in another file than the first, and each compiles the
    /// library alone.
    private func assertABodyEditCompilesTheLibraryAlone(configuration: [String]) throws {
        let tree = try buildFixture(configuration: configuration)

        try edit(tree, file: Self.shapeSource, replacing: "\"\\(name) with", with: "\"\\(name) having")
        let first = try compilesInLastSettle(tree: tree, step: "body edit")
        XCTAssertEqual(first.computed.count, 1, "the library alone:\n\(first.report)")
        XCTAssertTrue(first.computed.contains { $0.contains("/Sources/Models/Shape.swift") }, first.report)
        XCTAssertFalse(first.notComputed.isEmpty, "the app's compile is in the explanation:\n\(first.report)")

        try edit(tree, file: Self.geometrySource, replacing: "Double(shape.sides) * sideLength", with: "sideLength * Double(shape.sides)")
        let second = try compilesInLastSettle(tree: tree, step: "second body edit")
        XCTAssertEqual(second.computed.count, 1, "the library alone:\n\(second.report)")
        XCTAssertTrue(second.computed.contains { $0.contains("/Sources/Models/Geometry.swift") }, second.report)
    }

    /// A package of a library, `Models`, and an app that imports it, prepared and built clean
    /// with `configuration` added to its `semel.config`. Returns the tree it is under.
    private func buildFixture(configuration: [String]) throws -> URL {
        let tree    = try requireHome().appendingPathComponent("tree", isDirectory: true)
        let package = tree.appendingPathComponent(Self.packageName, isDirectory: true)
        let files: [String: String] = [
            "Package.swift": """
                // swift-tools-version: 5.9
                import PackageDescription

                let package = Package(
                    name: "Edits",
                    platforms: [.macOS(.v13)],
                    targets: [
                        .target(name: "Models"),
                        .executableTarget(name: "App", dependencies: ["Models"]),
                    ]
                )

                """,
            Self.shapeSource: """
                public struct Shape {
                    public let name: String
                    public let sides: Int

                    public init(name: String, sides: Int) {
                        self.name = name
                        self.sides = sides
                    }

                    public func describe() -> String {
                        "\\(name) with \\(sides) sides"
                    }
                }

                """,
            Self.geometrySource: """
                public enum Geometry {
                    public static func perimeter(of shape: Shape, sideLength: Double) -> Double {
                        Double(shape.sides) * sideLength
                    }

                    @inlinable
                    public static func doubled(_ value: Int) -> Int {
                        value * 2
                    }
                }

                """,
            "Sources/App/main.swift": """
                import Models

                let square = Shape(name: "square", sides: 4)
                print(square.describe(), Geometry.perimeter(of: square, sideLength: 2), Geometry.doubled(21))

                """,
        ]
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            let file = package.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try EndToEndRun.run("semel-swift", arguments: ["prepare", package.path, "--platform", "macos"],
                            environment: environment, timeout: 300, step: "prepare")
        if !configuration.isEmpty {
            let config = package.appendingPathComponent("semel.config")
            let written = try String(contentsOf: config, encoding: .utf8)
            try Data((written + configuration.joined(separator: "\n") + "\n").utf8).write(to: config)
        }
        let output = try semel("base \(tree.path)", "build \(Self.packageName)", step: "build")
        XCTAssertTrue(output.contains("no errors"), output)
        return tree
    }

    private func edit(_ tree: URL, file: String, replacing original: String, with replacement: String) throws {
        let source = tree.appendingPathComponent(Self.packageName).appendingPathComponent(file)
        let text   = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains(original), "\(file) holds \(original)")
        try Data(text.replacingOccurrences(of: original, with: replacement).utf8).write(to: source)
    }

    /// The `SwiftCompiler` lines of the app's explanation after building again: those that ran
    /// and those that did not.
    private func compilesInLastSettle(tree: URL, step: String) throws
        -> (computed: [String], notComputed: [String], report: String) {
        let build = try semel("base \(tree.path)", "build \(Self.packageName)", step: step)
        XCTAssertTrue(build.contains("no errors"), build)
        let explanation = try semel("base \(tree.path)", "explain output:/\(Self.packageName)/App", step: "explain")
        // A compile that ran names the wire that woke it: the edited source, or the module.
        let compiles    = explanation.components(separatedBy: "\n").filter { $0.contains("SwiftCompiler #") }
        let computed    = compiles.filter { $0.contains("— computed") }
        let notComputed = compiles.filter { !$0.contains("— computed") }
        XCTAssertFalse(compiles.isEmpty, explanation)
        return (computed, notComputed, build + "\n" + explanation)
    }

    /// One `semel` session over the server, its output whatever its status.
    private func semel(_ arguments: String..., step: String) throws -> String {
        let process = ManagedProcess(executable: EndToEndRun.binary("semel"), arguments: arguments, environment: environment)
        try process.start()
        guard process.waitForExit(timeout: 300) != nil else {
            process.kill()
            _ = process.waitForExit(timeout: 5)
            throw EndToEndFailure(step: step, message: "timed out", commandLine: process.commandLine, outputTail: process.outputTail())
        }
        return process.output
    }
}
