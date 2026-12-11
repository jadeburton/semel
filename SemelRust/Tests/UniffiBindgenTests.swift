//
//  UniffiBindgenTests.swift
//  SemelRustTests
//
//  The Swift side of a crate's UniFFI interface, from the crate's own bindgen run on the
//  Mac (B-172).
//

@testable import SemelRust
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class UniffiBindgenTests: SemelRustTestCase {

    private let descriptor = ToolDescriptor(name: "cargo", version: "cargo 1.94.1 (29ea6fb6a 2026-03-24)", platform: "macOS",
                                            architecture: "arm64", recursiveHash: nil)
    private var executor: RecordingToolRunner!

    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
    }

    private func process() throws -> ProcessOutput {
        let configuration = ["toolDescriptor.name=\(descriptor.name)",
                             "toolDescriptor.version=\(descriptor.version)",
                             "toolDescriptor.platform=\(descriptor.platform)",
                             "toolDescriptor.architecture=\(descriptor.architecture)",
                             "rustcPath=/toolchain/bin/rustc",
                             "library=chat_core",
                             "bindgen=uniffi-bindgen",
                             "features=bindgen"].joined(separator: "\n")
        let node = try UniffiBindgen(thisNode: NodeRecord(id: 1, kind: UniffiBindgen.kind,
                                                          properties: ["crateFolder": "input:/chat/rust",
                                                                       "vendorFolder": "input:/app/Dependencies/Cargo"]))
        return try node.process(input: ProcessInput(inputValues: [
            UniffiBindgen.configuration: ["configuration": .value(try configuration.intern())],
            UniffiBindgen.crate: ["input:/chat/rust/src/lib.rs": .value(try "fn".intern())],
            UniffiBindgen.vendor: [:],
        ]))
    }

    /// The crate's bindgen runs on the Mac over the library a build of the library leaves
    /// where Cargo puts what was asked for, with the features it needs; the Swift source is
    /// one port, and the header with the map renamed as a compile finds it the other.
    func test_runsTheCratesBindgenAndPublishesTheSourceAndTheModule() throws {
        executor.producedTrees["bindings"] = ["chat_core.swift": Array("import chat_coreFFI".utf8),
                                              "chat_coreFFI.h": Array("void f(void);".utf8),
                                              "chat_coreFFI.modulemap": Array("module chat_coreFFI {}".utf8)]

        let output = try process()

        XCTAssertEqual(executor.lastArguments, ["run", "--bin", "uniffi-bindgen", "--release", "--locked", "--offline",
                                                "--manifest-path", "Cargo.toml", "--features", "bindgen",
                                                "--", "generate", "--library", "target/release/libchat_core.a",
                                                "--language", "swift", "--out-dir", "bindings"])
        XCTAssertEqual(try output.outputValues[UniffiBindgen.swift]?.expectValue().resolveAsString(), "import chat_coreFFI")
        let headers: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[UniffiBindgen.headers]).expectValue().resolveAsString())
        XCTAssertEqual(headers.entries.map(\.path), ["chat_coreFFI.h", "module.modulemap"])
    }

    /// Cargo keeps what a build makes along the way where it likes (since 1.100 under
    /// `build/<crate>/<hash>/out`, before that in `deps`), and puts only what was asked for
    /// at a known path: the library is asked for first, with the bindgen's features, and laid
    /// where that build left it for the run of the bindgen.
    func test_theLibraryIsBuiltOnItsOwnAndHandedToTheBindgenRun() throws {
        executor.producedFiles["target/release/libchat_core.a"] = Array("!<arch>\n".utf8)
        executor.producedTrees["bindings"] = ["chat_core.swift": Array("import chat_coreFFI".utf8)]

        _ = try process()

        let invocations = executor.invocations
        XCTAssertEqual(invocations.map(\.arguments.first), ["build", "run"])
        let build = try XCTUnwrap(invocations.first)
        XCTAssertEqual(build.arguments, ["build", "--lib", "--release", "--locked", "--offline",
                                         "--manifest-path", "Cargo.toml", "--features", "bindgen"])
        XCTAssertEqual(build.expectedOutputFileNames, ["target/release/libchat_core.a"])
        let run = try XCTUnwrap(invocations.last)
        XCTAssertTrue(run.inputFileNames.contains("target/release/libchat_core.a"))
    }

    /// A library that does not build is the build's failure, and nothing runs over it.
    func test_aLibraryThatDoesNotBuildFailsWithoutRunningTheBindgen() throws {
        executor.exitCode = 101

        let output = try process()

        XCTAssertEqual(executor.invocations.map(\.arguments.first), ["build"])
        XCTAssertNotNil(output.outputValues[UniffiBindgen.swift]?.errorDocument)
    }

    /// No Swift source written is said, not published as nothing.
    func test_noSourceWrittenIsAnError() throws {
        executor.producedTrees["bindings"] = ["chat_coreFFI.h": Array("void f(void);".utf8)]

        let output = try process()

        XCTAssertNotNil(output.outputValues[UniffiBindgen.swift]?.errorDocument)
    }
}
