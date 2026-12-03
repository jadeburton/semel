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

    /// The crate's bindgen runs on the Mac over the library its own build leaves, with the
    /// features it needs; the Swift source is one port, and the header with the map renamed
    /// as a compile finds it the other.
    func test_runsTheCratesBindgenAndPublishesTheSourceAndTheModule() throws {
        executor.producedTrees["bindings"] = ["chat_core.swift": Array("import chat_coreFFI".utf8),
                                              "chat_coreFFI.h": Array("void f(void);".utf8),
                                              "chat_coreFFI.modulemap": Array("module chat_coreFFI {}".utf8)]

        let output = try process()

        XCTAssertEqual(executor.lastArguments, ["run", "--bin", "uniffi-bindgen", "--release", "--locked", "--offline",
                                                "--manifest-path", "Cargo.toml", "--features", "bindgen",
                                                "--", "generate", "--library", "target/release/deps/libchat_core.a",
                                                "--language", "swift", "--out-dir", "bindings"])
        XCTAssertEqual(try output.outputValues[UniffiBindgen.swift]?.expectValue().resolveAsString(), "import chat_coreFFI")
        let headers: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[UniffiBindgen.headers]).expectValue().resolveAsString())
        XCTAssertEqual(headers.entries.map(\.path), ["chat_coreFFI.h", "module.modulemap"])
    }

    /// No Swift source written is said, not published as nothing.
    func test_noSourceWrittenIsAnError() throws {
        executor.producedTrees["bindings"] = ["chat_coreFFI.h": Array("void f(void);".utf8)]

        let output = try process()

        XCTAssertNotNil(output.outputValues[UniffiBindgen.swift]?.errorDocument)
    }
}
