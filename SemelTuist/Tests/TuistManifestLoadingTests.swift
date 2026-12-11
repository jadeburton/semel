//
//  TuistManifestLoadingTests.swift
//  SemelTuistTests
//
//  Reading what a manifest prints into the typed description, and the loader node that
//  runs it: the command line it asks for, and one value for one manifest however the run
//  that printed it ordered its dictionaries and sets.
//

import Foundation
import SemelDatabaseModels
import SemelNodeKit
@testable import SemelTuist
import XCTest

final class TuistManifestLoadingTests: SemelTuistTestCase {

    // MARK: - The dump

    func test_readsTheJSONBetweenTheMarkersAndNothingElse() throws {
        let output = "a print of the manifest's own\nTUIST_MANIFEST_START\n{\"name\":\"P\"}\nTUIST_MANIFEST_END\nanother\n"

        XCTAssertEqual(try TuistManifestDump.json(inOutput: output), "{\"name\":\"P\"}")
        XCTAssertEqual(TuistManifestLoader.printedOutsideMarkers(output), "a print of the manifest's own\nanother")
        XCTAssertThrowsError(try TuistManifestDump.json(inOutput: "no project here")) { error in
            XCTAssertEqual(error as? TuistManifestDump.Failure, .noManifestPrinted)
        }
    }

    func test_readsTheFixturesProjectIntoTheTypedDescription() throws {
        let project = try TuistManifestDump.project(fromJSON: Dumps.helloTuist, callerRoot: RecordingToolRunner.sandboxPath)

        XCTAssertEqual(project.name, "HelloTuist")
        XCTAssertNil(project.settings, "no settings stated is Tuist's default, resolved where it is read")
        XCTAssertEqual(project.targets.map(\.name), ["HelloTuist", "GreetingKit"], "the manifest's order")
        let app = try XCTUnwrap(project.targets.first)
        XCTAssertEqual(app.product, .app)
        XCTAssertEqual(app.destinations, ["iPad", "iPhone", "macWithiPadDesign"], "a set, sorted")
        XCTAssertEqual(app.deploymentTargets, ["iOS": "18.0"])
        XCTAssertEqual(app.infoPlist, .extendingDefault(["CFBundleDisplayName": .string("Hello Tuist"),
                                                         "UILaunchScreen": .dictionary([:])]))
        XCTAssertEqual(app.sources, [TuistSourceGlob(glob: TuistPath(path: "App/Sources/**", anchor: .manifest),
                                                     excluding: [], compilerFlags: nil)])
        XCTAssertEqual(app.resources, [.glob(pattern: TuistPath(path: "App/Resources/**", anchor: .manifest), excluding: [])])
        XCTAssertEqual(app.dependencies, [.target(name: "GreetingKit")])
        XCTAssertEqual(project.targets.last?.product, .staticFramework)
        XCTAssertEqual(project.unsupported, [], "everything the fixture asks for is built")
    }

    func test_oneManifestIsOneValueWhateverOrderTheRunPrintedItIn() throws {
        let first  = try TuistManifestDump.project(fromJSON: Dumps.helloTuist, callerRoot: RecordingToolRunner.sandboxPath)
        let second = try TuistManifestDump.project(fromJSON: Dumps.helloTuistReordered, callerRoot: RecordingToolRunner.sandboxPath)

        XCTAssertEqual(try first.canonicalJSON(), try second.canonicalJSON())
        XCTAssertEqual(try TuistProjectDescription.decode(json: try first.canonicalJSON()), first, "the published value reads back")
    }

    func test_namesWhatTheManifestAsksForThatIsNotBuilt() throws {
        let project = try TuistManifestDump.project(fromJSON: Dumps.rich, callerRoot: RecordingToolRunner.sandboxPath)

        XCTAssertEqual(project.unsupported, [
            "project: packages",
            "target App: compiler flags on Sources/**",
            "target App: dependency external(Alamofire)",
            "target App: resource tags (on-demand resources)",
            "target App: scripts",
        ])
        let app = try XCTUnwrap(project.targets.first)
        XCTAssertEqual(app.dependencies, [.target(name: "Kit"), .sdk(name: "UIKit", kind: .framework, isOptional: true)],
                       "a dependency Semel does not build is named, not kept")
        XCTAssertEqual(app.infoPlist, .file(TuistPath(path: "Info.plist", anchor: .manifest)))
        XCTAssertEqual(app.settings?.defaultSettings, .essential(excluding: []))
        XCTAssertEqual(project.settings?.defaultSettings, .recommended(excluding: ["X", "Z"]), "a set, sorted")
        XCTAssertEqual(project.settings?.base["LIST"], .array(["x", "y"]))
        XCTAssertEqual(project.settings?.configurations.map(\.name), ["Debug", "Release"])
        XCTAssertEqual(project.settings?.configurations.last?.xcconfig, TuistPath(path: "r.xcconfig", anchor: .manifest))
        XCTAssertEqual(project.targets.last?.infoPlist, .dictionary(["K": .boolean(true), "N": .integer(3)]))
    }

    func test_aPathRelativeToItsCallerNamesTheCallerInTheInputFileSystem() throws {
        let project = try TuistManifestDump.project(fromJSON: Dumps.rich, callerRoot: RecordingToolRunner.sandboxPath)
        let glob = try XCTUnwrap(project.targets.first?.sources.last?.glob)

        XCTAssertEqual(glob, TuistPath(path: "Shared/*.swift", anchor: .currentFile,
                                       callerPath: "input:/repo/Tuist/ProjectDescriptionHelpers/Shared.swift"),
                       "the sandbox's name is in no published value")
        XCTAssertEqual(TuistManifestDump.relative("/tmp/box/input:/a.swift", under: "/private/tmp/box"), "input:/a.swift",
                       "either name macOS gives a temporary folder")
    }

    // MARK: - The node

    private let descriptor = ToolDescriptor(name: "swift", version: "6.4", platform: "macos", architecture: "arm64", recursiveHash: nil)
    private let manifestPath = "input:/repo/Project.swift"

    private func loaderOutput(runner: RecordingToolRunner) throws -> ProcessOutput {
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: runner)
        let configuration = """
            toolDescriptor.name=swift
            toolDescriptor.version=6.4
            toolDescriptor.platform=macos
            toolDescriptor.architecture=arm64
            sdkPath=/SDKs/MacOSX.sdk
            """
        let node = try TuistManifestLoader(thisNode: NodeRecord(id: 1, kind: TuistManifestLoader.kind))
        return try node.process(input: ProcessInput(inputValues: [
            TuistManifestLoader.configuration:      ["config": .value(try configuration.intern())],
            TuistManifestLoader.manifest:           [manifestPath: .value(try "import ProjectDescription".intern())],
            TuistManifestLoader.descriptionModule:  ["ProjectDescription.swiftmodule": .value(try "module".intern())],
            TuistManifestLoader.descriptionLibrary: ["libProjectDescription.dylib": .value(try "library".intern())],
        ]))
    }

    func test_runsTheManifestInImmediateModeConfinedAgainstTheBuiltLibrary() throws {
        let runner = RecordingToolRunner()
        runner.standardOutput = "TUIST_MANIFEST_START\n\(Dumps.helloTuist)\nTUIST_MANIFEST_END\n"

        let output = try loaderOutput(runner: runner)

        let invocation = try XCTUnwrap(runner.invocations.first)
        XCTAssertEqual(invocation.arguments, ["-suppress-warnings", "-sdk", "/SDKs/MacOSX.sdk",
                                              "-module-cache-path", ".semel-derived/module-cache",
                                              "-I", "tuist-description", "-L", "tuist-description", "-lProjectDescription",
                                              manifestPath, "--tuist-dump"])
        XCTAssertEqual(invocation.environment, [ToolSandbox.confinementKey: "true"])
        XCTAssertEqual(invocation.inputFileNames, [manifestPath, "tuist-description/ProjectDescription.swiftmodule",
                                                   "tuist-description/libProjectDescription.dylib"])
        guard case .value(let hash) = output.outputValues[TuistManifestLoader.description] else {
            return XCTFail("no description: \(String(describing: output.outputValues[TuistManifestLoader.description]))")
        }
        XCTAssertEqual(try TuistProjectDescription.decode(json: try hash.resolveAsString()).name, "HelloTuist")
    }

    /// Decision 3: manifests are hermetic. Tuist hands a manifest the `TUIST_*` variables of
    /// its own environment, which `Environment` reads; Semel hands it none, whatever the
    /// server's environment holds, so a manifest reading one sees its default. The runner
    /// makes a tool's environment rather than inheriting it (`LocalFileSystemToolTests`);
    /// this is the loader asking it for nothing more than the confinement.
    func test_aManifestIsGivenNoTuistVariableWhateverTheServersEnvironmentHolds() throws {
        setenv("TUIST_SEMEL_PROBE", "from the server", 1)
        defer { unsetenv("TUIST_SEMEL_PROBE") }
        let runner = RecordingToolRunner()
        runner.standardOutput = "TUIST_MANIFEST_START\n\(Dumps.helloTuist)\nTUIST_MANIFEST_END\n"

        _ = try loaderOutput(runner: runner)

        let invocation = try XCTUnwrap(runner.invocations.first)
        XCTAssertEqual(invocation.environment.keys.filter { $0.hasPrefix("TUIST_") }, [])
        XCTAssertEqual(invocation.environment, [ToolSandbox.confinementKey: "true"])
    }

    func test_aManifestThatFailsToCompileIsTheToolsError() throws {
        let runner = RecordingToolRunner()
        runner.exitCode = 1
        runner.standardError = "Project.swift:3:1: error: cannot find 'Projekt' in scope"

        let output = try loaderOutput(runner: runner)

        guard case .noValue(.error) = output.outputValues[TuistManifestLoader.description] else {
            return XCTFail("expected an error document, got \(String(describing: output.outputValues[TuistManifestLoader.description]))")
        }
    }
}
