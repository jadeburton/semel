//
//  CargoLibraryTests.swift
//  SemelRustTests
//
//  A crate's static library, built by cargo for the platform the Swift linker links for,
//  and published as an `.xcframework` slice is (B-172).
//

@testable import SemelRust
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class CargoLibraryTests: SemelRustTestCase {

    private let descriptor = ToolDescriptor(name: "cargo", version: "cargo 1.94.1 (29ea6fb6a 2026-03-24)", platform: "macOS",
                                            architecture: "arm64", recursiveHash: nil)
    private var executor: RecordingToolRunner!

    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
    }

    private func configuration(extra: [String] = []) -> String {
        (["toolDescriptor.name=\(descriptor.name)",
          "toolDescriptor.version=\(descriptor.version)",
          "toolDescriptor.platform=\(descriptor.platform)",
          "toolDescriptor.architecture=\(descriptor.architecture)",
          "rustcPath=/toolchain/bin/rustc",
          "library=chat_olm"] + extra).joined(separator: "\n")
    }

    private func process(target: String = "arm64-apple-ios17.0", crate: [String: String] = ["input:/chat/rust/src/lib.rs": "fn"],
                         headers: NodeValue? = nil) throws -> ProcessOutput {
        let node = try CargoLibrary(thisNode: NodeRecord(id: 1, kind: CargoLibrary.kind,
                                                         properties: ["crateFolder": "input:/chat/rust",
                                                                      "vendorFolder": "input:/app/Dependencies/Cargo"]))
        var inputs: [String: [String: NodeValue]] = [
            CargoLibrary.configuration: ["configuration": .value(try configuration().intern())],
            CargoLibrary.platform: ["platform": .value(try "target=\(target)\nsdk=iphoneos".intern())],
            CargoLibrary.crate: try crate.mapValues { .value(try $0.intern()) },
            CargoLibrary.vendor: ["input:/app/Dependencies/Cargo/uniffi-0.32.2/src/lib.rs": .value(try "pub".intern())],
            CargoLibrary.headersInput: [:],
        ]
        if let headers {
            inputs[CargoLibrary.headersInput] = ["headers": headers]
        }
        return try node.process(input: ProcessInput(inputValues: inputs))
    }

    private func tree(_ value: NodeValue?) throws -> TreeManifest {
        try TypeRegistry.decodeAndCast(encodedJSON: try XCTUnwrap(value).expectValue().resolveAsString())
    }

    // MARK: - Command line

    /// cargo builds the library for the Rust target of the linker's triple, offline and
    /// pinned to the lock, with the crate under `crate/`, the vendored crates under
    /// `vendor/` and a home pointing crates.io at them; rustc runs from beside cargo and
    /// records the sandbox as `/semel`.
    func test_buildsTheLibraryForTheLinkersTargetOfflineFromTheVendoredCrates() throws {
        executor.producedFiles["target/aarch64-apple-ios/release/libchat_olm.a"] = Array("archive".utf8)

        _ = try process()

        let run = try XCTUnwrap(executor.invocations.last)
        XCTAssertEqual(run.arguments, ["build", "--lib", "--target", "aarch64-apple-ios", "--release", "--locked", "--offline",
                                       "--manifest-path", "crate/Cargo.toml"])
        XCTAssertEqual(run.inputFileNames, ["crate/src/lib.rs", "vendor/uniffi-0.32.2/src/lib.rs", "cargo-home/config.toml"])
        XCTAssertEqual(run.environment["RUSTC"], "/toolchain/bin/rustc")
        XCTAssertEqual(run.environment["CARGO_HOME"], "cargo-home")
        XCTAssertEqual(run.environment["IPHONEOS_DEPLOYMENT_TARGET"], "17.0")
        XCTAssertEqual(run.environment["CARGO_ENCODED_RUSTFLAGS"], "--remap-path-prefix=\(ToolSandbox.realRootToken)=/semel")
    }

    /// The library is the slice's static library, the bindings' headers its headers, and
    /// the framework ports are empty, so whatever links or imports the binary target is
    /// wired as it is to a slice.
    func test_publishesTheLibraryAndTheHeadersAsASliceDoes() throws {
        executor.producedFiles["target/aarch64-apple-ios-sim/release/libchat_olm.a"] = Array("archive".utf8)
        let headers = TreeManifest(entries: [TreeManifestEntry(path: "module.modulemap", hash: try "module".intern(),
                                                               mode: FileMetadata.defaultMode)])

        let output = try process(target: "arm64-apple-ios17.0-simulator", headers: .value(try headers.toJSON().intern()))

        XCTAssertEqual(try tree(output.outputValues[CargoLibrary.libraries]).entries.map(\.path), ["libchat_olm.a"])
        XCTAssertEqual(try tree(output.outputValues[CargoLibrary.headers]).entries.map(\.path), ["module.modulemap"])
        XCTAssertEqual(try tree(output.outputValues[CargoLibrary.frameworks]).entries, [])
        XCTAssertEqual(try tree(output.outputValues[CargoLibrary.embeddedFrameworks]).entries, [])
    }

    // MARK: - Failures

    /// cargo's failure is on every port a consumer reads.
    func test_aFailedBuildIsOnEveryPort() throws {
        executor.exitCode = 101
        executor.errorOutput = "error[E0425]: cannot find value"

        let output = try process()

        for port in [CargoLibrary.libraries, CargoLibrary.headers, CargoLibrary.frameworks, CargoLibrary.embeddedFrameworks] {
            XCTAssertNotNil(output.outputValues[port]?.errorDocument, port)
        }
    }

    func test_aFileOutsideTheCrateIsRefused() {
        XCTAssertThrowsError(try process(crate: ["input:/chat/other/lib.rs": "fn"])) { error in
            XCTAssertEqual(error as? ErrorCondition,
                           .wireOutsideFolder(port: "crate", wire: "input:/chat/other/lib.rs", folder: "input:/chat/rust"))
        }
    }

    func test_aPlatformNoRustTargetBuildsForIsRefused() {
        XCTAssertThrowsError(try process(target: "arm64-apple-tvos17.0")) { error in
            XCTAssertEqual(error as? ErrorCondition, .noRustTarget(appleTarget: "arm64-apple-tvos17.0"))
        }
    }

    // MARK: - Targets

    func test_eachAppleTripleHasItsRustTarget() {
        let cases: [(String, String?, String?)] = [
            ("arm64-apple-ios17.0", "aarch64-apple-ios", "IPHONEOS_DEPLOYMENT_TARGET"),
            ("arm64-apple-ios17.0-simulator", "aarch64-apple-ios-sim", "IPHONEOS_DEPLOYMENT_TARGET"),
            ("x86_64-apple-ios17.0-simulator", "x86_64-apple-ios", "IPHONEOS_DEPLOYMENT_TARGET"),
            ("arm64-apple-macosx14.0", "aarch64-apple-darwin", "MACOSX_DEPLOYMENT_TARGET"),
            ("arm64-apple-macosx14.0-simulator", nil, nil),
            ("arm64-apple-tvos17.0", nil, nil),
            ("riscv-apple-ios17.0", nil, nil),
        ]
        for (apple, rust, variable) in cases {
            let target = RustTarget(appleTarget: apple)
            XCTAssertEqual(target?.triple, rust, apple)
            XCTAssertEqual(target?.deploymentVariable, variable, apple)
        }
        XCTAssertEqual(RustTarget(appleTarget: "arm64-apple-ios17.0")?.deploymentVersion, "17.0")
    }

    func test_readsCargosVersion() {
        XCTAssertEqual(CargoToolDiscovery.parseVersion(from: "cargo 1.94.1 (29ea6fb6a 2026-03-24)\n"),
                       "cargo 1.94.1 (29ea6fb6a 2026-03-24)")
        XCTAssertNil(CargoToolDiscovery.parseVersion(from: "rustc 1.94.1"))
    }
}
