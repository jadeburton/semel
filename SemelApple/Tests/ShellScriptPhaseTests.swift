//
//  ShellScriptPhaseTests.swift
//  SemelAppleTests
//
//  A run-script phase on an assembled bundle, run by the system's /bin/sh (B-172).
//

@testable import SemelApple
import Foundation
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class ShellScriptPhaseTests: XCTestCase {

    private let descriptor = ToolDescriptor(name: "sh", version: "test sh", platform: "macOS", architecture: "arm64",
                                            recursiveHash: nil)

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared = DataObjectStore(storeRoot: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-shell-script-tests/\(UUID().uuidString)", isDirectory: true))
        ToolRunnerRegistry.instance = ToolRunnerRegistry()
        try TypeRegistry.register(types: [TreeManifest.self, ErrorDocument.self])
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: try LocalFileSystemTool(localPath: "/bin/sh"))
    }

    /// Sparky's phase: the file copied into the bundle when the checkout has it, and
    /// nothing when it does not.
    private func run(withSecret: Bool, enabled: Bool = true) throws -> (added: TreeManifest, log: String) {
        let script = """
            if [ -f "${SRCROOT}/App/Secret.plist" ]; then
              cp "${SRCROOT}/App/Secret.plist" "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/"
            fi
            """
        let node = try ShellScriptPhase(thisNode: NodeRecord(id: 1, kind: ShellScriptPhase.kind, properties: [
            "script": Data(script.utf8).base64EncodedString(),
            "environment": #"{"SRCROOT":"input:/repo","UNLOCALIZED_RESOURCES_FOLDER_PATH":"Tiny.app"}"#,
        ]))
        let bundle = TreeManifest(entries: [TreeManifestEntry(path: "Info.plist", hash: try "plist".intern(), mode: FileMetadata.defaultMode)])
        let configuration = (["toolDescriptor.name=sh", "toolDescriptor.version=test sh", "toolDescriptor.platform=macOS",
                             "toolDescriptor.architecture=arm64"] + (enabled ? ["enabled=true"] : [])).joined(separator: "\n")
        let secret: NodeValue = withSecret ? .value(try "secret".intern()) : .noValue(reason: .initializing)
        let output = try node.process(input: ProcessInput(inputValues: [
            ShellScriptPhase.configuration: ["config": .value(try configuration.intern())],
            ShellScriptPhase.bundle: ["Tiny.app": .value(try bundle.toJSON().intern())],
            ShellScriptPhase.files: ["input:/repo/App/Secret.plist": secret],
        ]))
        let added: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[ShellScriptPhase.added]).expectValue().resolveAsString())
        return (added, try XCTUnwrap(output.outputValues[ShellScriptPhase.infoLog]).expectValue().resolveAsString())
    }

    func test_whatTheScriptAddsToTheBundleIsPublished() throws {
        let added = try run(withSecret: true).added

        XCTAssertEqual(added.entries.map(\.path), ["Secret.plist"])
        XCTAssertEqual(try XCTUnwrap(added.entries.first?.hash).resolveAsString(), "secret")
    }

    func test_aFileTheCheckoutLacksIsNotLaidAndTheScriptAddsNothing() throws {
        XCTAssertEqual(try run(withSecret: false).added.entries, [])
    }

    /// The engine runs the phase without such a file, rather than holding it as an input
    /// that has no value: Sparky's gitignored `GoogleService-Info.plist` is not in an
    /// agent's worktree.
    func test_thePhaseRunsWithoutAFileTheCheckoutLacks() {
        XCTAssertTrue(ShellScriptPhase.descriptor.toleratesAbsentValue(onInputPort: ShellScriptPhase.files))
    }

    /// A project that has not said its scripts may run builds as it did: nothing added,
    /// the log saying why.
    func test_aScriptRunsOnlyWhereTheProjectSaysItMay() throws {
        let notRun = try run(withSecret: true, enabled: false)

        XCTAssertEqual(notRun.added.entries, [])
        XCTAssertEqual(notRun.log, ShellScriptPhase.notEnabled)
    }
}
