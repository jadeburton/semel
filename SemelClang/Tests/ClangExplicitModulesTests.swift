//
//  ClangExplicitModulesTests.swift
//  SemelClangTests
//
//  Explicit clang modules (#276), each node's part on its own: the canonical form of a
//  recorded scan, a builder's command and what it refuses, the preprocessor's passes and
//  its explicit command, the compiler's, and the implicit command lines as they were. A
//  recording runner stands in for clang; ClangModuleChainTests runs the real one.
//

@testable import SemelClang
import XCTest
import SemelNodeKit
import SemelDatabaseModels

final class ClangExplicitModulesTests: SemelClangTestCase {

    private let descriptor = ToolDescriptor(name: "clang", version: "test-clang", platform: "macOS", architecture: "arm64",
                                            recursiveHash: nil)
    /// Made afresh for each test in `setUpWithError`.
    private var executor = RecordingToolRunner()

    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
    }

    // MARK: - A recorded scan

    /// Module A of a scan `semel-clang-scan` wrote, cut short: paths below the sandbox
    /// already relative, the SDK and the toolchain absolute.
    private let recordedScan = """
        {"modules":[{"name":"A","moduleMap":"./modules/A/module.modulemap","arguments":["-cc1","-fmodule-map-file=modules/B/module.modulemap","-o","explicit-modules/A.pcm",
        "-emit-module","-x","objective-c","modules/A/module.modulemap","-isysroot","/SDK/MacOSX.sdk","-resource-dir",
        "/Toolchain/usr/lib/clang/21","-fmodule-file=B=explicit-modules/B.pcm","-fdebug-compilation-dir=.","-fmodules",
        "-fmodule-name=A","-fno-implicit-modules","-D","FEATURE_X","-fdepfile-entry=/SDK/MacOSX.sdk/SDKSettings.json"],
        "dependencies":["B"],"files":["modules/A/module.modulemap","./modules/A/A.h","modules/B/module.modulemap",
        "/SDK/MacOSX.sdk/SDKSettings.json"]},
        {"name":"B","moduleMap":"modules/B/module.modulemap","arguments":["-cc1","-o","elsewhere/B.pcm","-emit-module","-x","objective-c","modules/B/module.modulemap"],
        "dependencies":[],"files":["modules/B/module.modulemap","modules/B/B.h"]}],
        "imports":["A","Foundation"],"files":["src/main.m"]}
        """

    private func canonical(_ text: String, roots: [String] = ["/SDK/MacOSX.sdk", "/Toolchain"]) throws -> ClangModuleScan {
        let raw = try JSONDecoder().decode(ClangModuleScan.Raw.self, from: Data(text.utf8))
        return try ClangModuleScan(raw: raw, machineRoots: roots)
    }

    /// Relative paths stay relative, every `.pcm` is `explicit-modules/<Name>.pcm`, the
    /// compilation directories are `/semel` and the module's home is the working directory,
    /// so the `.pcm` names no sandbox (the design's finding 6). The SDK's and the
    /// toolchain's files are left out of what a builder is given: they are machine facts.
    func test_aRecordedScansArgumentsAreMadeCanonical() throws {
        let text = recordedScan.replacingOccurrences(of: "\"imports\":[\"A\",\"Foundation\"]", with: "\"imports\":[\"A\"]")
        let scan = try canonical(text)
        let module = try XCTUnwrap(scan.module(named: "A"))
        XCTAssertEqual(module.arguments, [
            "-cc1", "-fmodule-map-file=modules/B/module.modulemap", "-o", "explicit-modules/A.pcm",
            "-emit-module", "-x", "objective-c", "modules/A/module.modulemap", "-isysroot", "/SDK/MacOSX.sdk", "-resource-dir",
            "/Toolchain/usr/lib/clang/21", "-fmodule-file=B=explicit-modules/B.pcm", "-fmodules",
            "-fmodule-name=A", "-fno-implicit-modules", "-D", "FEATURE_X", "-fdepfile-entry=/SDK/MacOSX.sdk/SDKSettings.json",
            "-fmodules-embed-all-files", "-fmodule-file-home-is-cwd", "-fdebug-compilation-dir=/semel",
            "-fcoverage-compilation-dir=/semel",
        ])
        // A module reading nothing below the sandbox — the SDK's — embeds nothing.
        XCTAssertFalse(ClangModuleScan.canonicalArguments(["-cc1"], module: "Foundation", embedsFiles: false)
                           .contains("-fmodules-embed-all-files"))
        XCTAssertEqual(module.inputFiles, ["modules/A/A.h", "modules/A/module.modulemap", "modules/B/module.modulemap"])
        XCTAssertEqual(module.dependencies, ["B"])
        XCTAssertEqual(module.moduleMap, "modules/A/module.modulemap")
        XCTAssertEqual(try XCTUnwrap(scan.module(named: "B")).arguments[1...2], ["-o", "explicit-modules/B.pcm"])
        XCTAssertEqual(scan.imports, ["A"])
        XCTAssertEqual(scan.textualFiles, ["src/main.m"])
        XCTAssertEqual(scan.modules.map(\.name), ["A", "B"])
    }

    /// An import the scan does not describe, and a file outside the sandbox that is not the
    /// machine's, are errors naming them.
    func test_aPathOutsideTheSandboxAndTheMachineFailsNamingIt() throws {
        XCTAssertThrowsError(try canonical(recordedScan)) { error in
            XCTAssertEqual(error as? ClangModuleError, .dependencyNotScanned(module: nil, dependency: "Foundation"))
        }
        let local = recordedScan
            .replacingOccurrences(of: "\"imports\":[\"A\",\"Foundation\"]", with: "\"imports\":[\"A\"]")
            .replacingOccurrences(of: "\"modules/B/B.h\"", with: "\"/usr/local/include/B.h\"")
        XCTAssertThrowsError(try canonical(local)) { error in
            XCTAssertEqual(error as? ClangModuleError, .pathOutsideSandbox(path: "/usr/local/include/B.h", module: "B"))
        }
        let argument = recordedScan
            .replacingOccurrences(of: "\"imports\":[\"A\",\"Foundation\"]", with: "\"imports\":[\"A\"]")
            .replacingOccurrences(of: "-fmodule-map-file=modules/B/module.modulemap", with: "-fmodule-map-file=/opt/B/module.modulemap")
        XCTAssertThrowsError(try canonical(argument)) { error in
            XCTAssertEqual(error as? ClangModuleError, .pathOutsideSandbox(path: "/opt/B/module.modulemap", module: "A"))
        }
    }

    /// The SDK by every name its folder has: the configured path, and a link beside it that
    /// clang names a framework's map by.
    func test_theMachineRootsAreTheSDKByEachOfItsNamesAndTheToolchain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-sdks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("MacOSX27.2.sdk")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("MacOSX.sdk"), withDestinationURL: real)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Other.sdk"), withIntermediateDirectories: true)

        let roots = ClangModuleScan.machineRoots(sdkPath: real.path, clangPath: "/Toolchain/usr/bin/clang")
        XCTAssertTrue(roots.contains(real.path))
        XCTAssertTrue(roots.contains(folder.appendingPathComponent("MacOSX.sdk").path))
        XCTAssertFalse(roots.contains(folder.appendingPathComponent("Other.sdk").path))
        XCTAssertTrue(roots.contains("/Toolchain"))
    }

    // MARK: - The builder

    private func builder(module: String = "A", arguments: [String]) throws -> ClangModuleBuilder {
        try ClangModuleBuilder(thisNode: NodeRecord(id: 3, kind: ClangModuleBuilder.kind, properties: [
            ClangModuleBuilder.moduleProperty:    module,
            ClangModuleBuilder.argumentsProperty: try arguments.toJSON(),
            "toolDescriptor.name":         descriptor.name,
            "toolDescriptor.version":      descriptor.version,
            "toolDescriptor.platform":     descriptor.platform,
            "toolDescriptor.architecture": descriptor.architecture,
            ClangModuleBuilder.sdkPathProperty: "/SDK/MacOSX.sdk",
        ]))
    }

    private func tree(_ files: [String: String]) throws -> NodeValue {
        let entries = try files.map { TreeManifestEntry(path: $0.key, hash: try $0.value.intern(), mode: FileMetadata.defaultMode) }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    /// clang runs the command as the scan gave it, over the files at the importer's paths
    /// and the dependencies' closures, and the closure published is theirs with this one's.
    func test_theBuilderRunsItsCommandOverItsFilesAndItsDependenciesClosures() throws {
        executor.producedFiles["explicit-modules/A.pcm"] = Array("A's module".utf8)
        let arguments = ["-cc1", "-emit-module", "-o", "explicit-modules/A.pcm", "modules/A/module.modulemap"]
        let output = try builder(arguments: arguments).process(input: ProcessInput(inputValues: [
            ClangModuleBuilder.trees:   ["moduleTrees Chain": try tree(["modules/A/module.modulemap": "module A {}", "modules/A/A.h": ""])],
            ClangModuleBuilder.files:   ["input:/app/Shared.h": .value(try "".intern())],
            ClangModuleBuilder.modules: ["B": try tree(["explicit-modules/B.pcm": "B", "explicit-modules/C.pcm": "C"])],
        ]))

        let invocation = try XCTUnwrap(executor.invocations.last)
        XCTAssertEqual(invocation.arguments, arguments)
        XCTAssertEqual(invocation.expectedOutputFileNames, ["explicit-modules/A.pcm"])
        XCTAssertEqual(invocation.inputFileNames, ["input:/app/Shared.h", "modules/A/A.h", "modules/A/module.modulemap",
                                                   "explicit-modules/B.pcm", "explicit-modules/C.pcm"])
        let closure: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[ClangModuleBuilder.closure]).expectValue().resolveAsString())
        XCTAssertEqual(closure.entries.map(\.path), ["explicit-modules/A.pcm", "explicit-modules/B.pcm", "explicit-modules/C.pcm"])
        XCTAssertEqual(try XCTUnwrap(output.outputValues[ClangModuleBuilder.module]).expectValue().resolve(), Array("A's module".utf8))
    }

    /// A `.pcm` that names the folder it was built in would be another value in every
    /// sandbox: refused, on both ports, rather than published for the roster to catch.
    func test_aModuleNamingItsSandboxIsRefused() throws {
        executor.producedFiles["explicit-modules/A.pcm"] = Array("CPCH /tmp/recording-tool-sandbox/modules/A/A.h".utf8)
        let output = try builder(arguments: ["-cc1", "-o", "explicit-modules/A.pcm"]).process(input: ProcessInput(inputValues: [:]))

        for port in [ClangModuleBuilder.module, ClangModuleBuilder.closure] {
            let document = try XCTUnwrap(output.outputValues[port]?.errorDocument, "\(port) is not refused")
            guard case .engine(.toolOutputNamesItsSandbox(let tool, let file)) = document.diagnostic else {
                return XCTFail("\(document)")
            }
            XCTAssertEqual(tool, "clang")
            XCTAssertEqual(file, "explicit-modules/A.pcm")
        }
    }

    /// One module in two contexts below one builder — two files at one name — is an error
    /// naming the path and both dependencies.
    func test_twoClosuresHoldingOneModuleDifferentlyAreAnErrorNamingBoth() throws {
        XCTAssertThrowsError(try builder(arguments: ["-cc1"]).process(input: ProcessInput(inputValues: [
            ClangModuleBuilder.modules: ["B": try tree(["explicit-modules/D.pcm": "one"]),
                                         "C": try tree(["explicit-modules/D.pcm": "two"])],
        ]))) { error in
            let collision = error as? TreeMerge.Collision
            XCTAssertEqual(collision?.path, "explicit-modules/D.pcm")
            XCTAssertEqual(Set([collision?.first, collision?.second].compactMap { $0 }), ["B", "C"])
        }
    }

    // MARK: - The files of a tree

    /// The files a module reads, at the importer's paths, and the link a path passes
    /// through with what it names.
    func test_aModulesFilesAreTheSubsetItReadsAndTheLinksOnTheWay() throws {
        let manifest = TreeManifest(entries: [
            TreeManifestEntry(path: "Kit.framework/Headers", symbolicLinkTarget: "Versions/Current/Headers"),
            TreeManifestEntry(path: "Kit.framework/Versions/Current", symbolicLinkTarget: "A"),
            TreeManifestEntry(path: "Kit.framework/Versions/A/Headers/Kit.h", hash: "kit", mode: FileMetadata.defaultMode),
            TreeManifestEntry(path: "Kit.framework/Versions/A/Headers/Other.h", hash: "other", mode: FileMetadata.defaultMode),
            TreeManifestEntry(path: "Kit.framework/Modules/module.modulemap", hash: "map", mode: FileMetadata.defaultMode),
        ])
        let entries = try manifest.entries(reaching: ["frameworks/Kit.framework/Headers/Kit.h",
                                                      "frameworks/Kit.framework/Modules/module.modulemap"],
                                           under: "frameworks")
        XCTAssertEqual(entries.map(\.path), ["frameworks/Kit.framework/Headers", "frameworks/Kit.framework/Modules/module.modulemap",
                                             "frameworks/Kit.framework/Versions/A/Headers/Kit.h",
                                             "frameworks/Kit.framework/Versions/Current"])
        XCTAssertThrowsError(try manifest.entries(reaching: ["frameworks/Kit.framework/Gone.h"], under: "frameworks"))
    }

    // MARK: - The preprocessor's passes

    private let explicitSettings = ["modules": "true", "explicitModules": "true", "objectiveCARC": "true", "moduleName": "App",
                                    "sdkPath": "/SDK/MacOSX.sdk"]

    private func preprocessorInput(source: String = "input:/app/Main.m", settings: [String: String],
                                   extra: [String: [String: NodeValue]] = [:]) throws -> ProcessInput {
        var configuration = """
            toolDescriptor.name=\(descriptor.name)
            toolDescriptor.version=\(descriptor.version)
            toolDescriptor.platform=\(descriptor.platform)
            toolDescriptor.architecture=\(descriptor.architecture)
            target=arm64-apple-macos14.0
            cStandard=c17
            """
        for (key, value) in settings.sorted(by: { $0.key < $1.key }) {
            configuration += "\n\(key)=\(value)"
        }
        var inputValues: [String: [String: NodeValue]] = [
            ClangPreprocessor.configuration:    ["config": .value(try configuration.intern())],
            ClangPreprocessor.sourceFileInput:  [source: .value(try "@import A;".intern())],
            ClangPreprocessor.includeFileLists: [source: .value(try "".intern())],
            ClangPreprocessor.headerInputFiles: [:],
            ClangPreprocessor.moduleTrees:      ["Chain": try tree(["A/module.modulemap": "module A {}", "A/A.h": "",
                                                                    "B/module.modulemap": "module B {}", "B/B.h": ""])],
        ]
        inputValues.merge(extra) { _, new in new }
        return ProcessInput(inputValues: inputValues)
    }

    private func scanValue(defines: [String] = []) throws -> NodeValue {
        let defineArguments = defines.flatMap { ["-D", $0] }
        let scan = ClangModuleScan(imports: ["A", "Foundation"], modules: [
            .init(name: "A", moduleMap: "modules/A/module.modulemap", arguments: ["-cc1", "-o", "explicit-modules/A.pcm"] + defineArguments, dependencies: ["B", "Foundation"],
                  inputFiles: ["modules/A/A.h", "modules/A/module.modulemap", "modules/B/module.modulemap"]),
            .init(name: "B", moduleMap: "modules/B/module.modulemap", arguments: ["-cc1", "-o", "explicit-modules/B.pcm"] + defineArguments, dependencies: [],
                  inputFiles: ["modules/B/B.h", "modules/B/module.modulemap"]),
            .init(name: "Foundation", moduleMap: "/SDK/MacOSX.sdk/System/Library/Frameworks/Foundation.framework/Modules/module.modulemap", arguments: ["-cc1", "-o", "explicit-modules/Foundation.pcm", "-fsystem-module"] + defineArguments,
                  dependencies: [], inputFiles: []),
        ], textualFiles: ["input:/app/Main.m"])
        return .value(try scan.toJSON().intern())
    }

    private func preprocessor() throws -> ClangPreprocessor {
        try ClangPreprocessor(thisNode: NodeRecord(id: 1, kind: ClangPreprocessor.kind))
    }

    /// With every header in, the first pass asks for the scan, runs nothing and says what
    /// it waits for on every port.
    func test_anExplicitSourceAsksForItsScanFirstAndRunsNothing() throws {
        let output = try preprocessor().process(input: try preprocessorInput(settings: explicitSettings))

        XCTAssertTrue(executor.invocations.isEmpty, "\(executor.invocations.map(\.arguments))")
        let scanSpec = try XCTUnwrap(output.inputWireSpecs[ClangPreprocessor.moduleScan]?[ClangPreprocessor.moduleScanWire])
        XCTAssertEqual(scanSpec.typeName, "ClangModuleScanner")
        XCTAssertEqual(scanSpec.outputPort, ClangModuleScanner.scan)
        XCTAssertEqual(Set(scanSpec.inputs.map(\.portName)),
                       [ClangPreprocessor.configuration, ClangPreprocessor.sourceFileInput, ClangPreprocessor.moduleTrees])
        XCTAssertEqual(output.inputWireSpecs[ClangPreprocessor.precompiledModules], [:])
        let waiting = try XCTUnwrap(output.outputValues[ClangPreprocessor.output]?.errorDocument)
        guard case .engine(.inputsWithoutValue(.moduleScan, let paths)) = waiting.diagnostic else {
            return XCTFail("\(waiting)")
        }
        XCTAssertEqual(paths, ["input:/app/Main.m"])
        XCTAssertEqual(output.outputValues[ClangPreprocessor.precompiledModules], output.outputValues[ClangPreprocessor.output])
    }

    /// With the scan in, one builder per direct import, by name, each read at its closure;
    /// a dependency's builder is inside its importer's spec, and a module's files come from
    /// the tree that placed them, by the source of the importer's own wire.
    func test_withTheScanInItAsksForABuilderPerDirectImport() throws {
        let output = try preprocessor().process(input: try preprocessorInput(settings: explicitSettings, extra: [
            ClangPreprocessor.moduleScan: [ClangPreprocessor.moduleScanWire: try scanValue()],
        ]))

        XCTAssertTrue(executor.invocations.isEmpty)
        let builders = try XCTUnwrap(output.inputWireSpecs[ClangPreprocessor.precompiledModules])
        XCTAssertEqual(Set(builders.keys), ["A", "Foundation"])
        let builderOfA = try XCTUnwrap(builders["A"])
        XCTAssertEqual(builderOfA.typeName, "ClangModuleBuilder")
        XCTAssertEqual(builderOfA.outputPort, ClangModuleBuilder.closure)
        let properties = Dictionary(uniqueKeysWithValues: builderOfA.properties.map { ($0.key, $0.value) })
        XCTAssertEqual(properties["module"], "A")
        XCTAssertEqual(try [String].fromJSON(try XCTUnwrap(properties["arguments"])), ["-cc1", "-o", "explicit-modules/A.pcm"])
        XCTAssertEqual(properties["toolDescriptor.version"], "test-clang")
        XCTAssertEqual(properties["sdkPath"], "/SDK/MacOSX.sdk")

        let dependencies = try XCTUnwrap(builderOfA.inputs.first { $0.portName == ClangModuleBuilder.modules })
        XCTAssertEqual(dependencies.wires.map(\.name), ["B", "Foundation"])
        let trees = try XCTUnwrap(builderOfA.inputs.first { $0.portName == ClangModuleBuilder.trees })
        let files = try XCTUnwrap(trees.wires.first?.node)
        XCTAssertEqual(files.typeName, "ClangModuleFiles")
        let input = try preprocessorInput(settings: explicitSettings)
        XCTAssertEqual(files.inputs.first?.wires.first?.node, input.source(ofWire: "Chain", onPort: ClangPreprocessor.moduleTrees))
        let filesProperties = Dictionary(uniqueKeysWithValues: files.properties.map { ($0.key, $0.value) })
        XCTAssertEqual(filesProperties["under"], "modules")
        // A's files and B's, which A's headers may name by path; Foundation's are the SDK's.
        XCTAssertEqual(try [String].fromJSON(try XCTUnwrap(filesProperties["paths"])),
                       ["modules/A/A.h", "modules/A/module.modulemap", "modules/B/B.h", "modules/B/module.modulemap"])

        // An SDK module reads nothing of the importer's: no wire but its dependencies'.
        XCTAssertEqual(try XCTUnwrap(builders["Foundation"]).inputs, [])
    }

    /// With every closure in: `clang -E` with no module cache, `-fno-implicit-modules` and a
    /// `-fmodule-file=` per direct import, the closures' files placed, and the merged
    /// closure published for the compiler.
    func test_withEveryClosureInThePreprocessIsExplicit() throws {
        executor.producedFiles["input:/app/Main.m.p"] = Array("int x;".utf8)
        let output = try preprocessor().process(input: try preprocessorInput(settings: explicitSettings, extra: [
            ClangPreprocessor.moduleScan:         [ClangPreprocessor.moduleScanWire: try scanValue()],
            ClangPreprocessor.precompiledModules: ["A": try tree(["explicit-modules/A.pcm": "A", "explicit-modules/B.pcm": "B",
                                                                  "explicit-modules/Foundation.pcm": "F"]),
                                                   "Foundation": try tree(["explicit-modules/Foundation.pcm": "F"])],
        ]))

        let invocation = try XCTUnwrap(executor.invocations.last)
        let arguments = invocation.arguments
        XCTAssertTrue(arguments.contains("-fno-implicit-modules"), "\(arguments)")
        XCTAssertEqual(arguments.filter { $0.hasPrefix("-fmodule-file=") },
                       ["-fmodule-file=A=explicit-modules/A.pcm", "-fmodule-file=Foundation=explicit-modules/Foundation.pcm"])
        XCTAssertFalse(arguments.contains { $0.hasPrefix("-fmodules-cache-path") }, "\(arguments)")
        XCTAssertTrue(arguments.contains("-fmodule-name=App"), "\(arguments)")
        // Every module's map, so a `.pcm`'s relative umbrella names the map's folder.
        XCTAssertEqual(arguments.filter { $0.hasPrefix("-fmodule-map-file=") }, [
            "-fmodule-map-file=/SDK/MacOSX.sdk/System/Library/Frameworks/Foundation.framework/Modules/module.modulemap",
            "-fmodule-map-file=modules/A/module.modulemap", "-fmodule-map-file=modules/B/module.modulemap",
        ])
        for path in ["explicit-modules/A.pcm", "explicit-modules/B.pcm", "explicit-modules/Foundation.pcm", "modules/A/A.h"] {
            XCTAssertTrue(invocation.inputFileNames.contains(path), "\(path) is not placed: \(invocation.inputFileNames)")
        }
        let closure: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[ClangPreprocessor.precompiledModules]).expectValue().resolveAsString())
        XCTAssertEqual(closure.entries.map(\.path), ["explicit-modules/A.pcm", "explicit-modules/B.pcm",
                                                     "explicit-modules/Foundation.pcm"])
    }

    /// A module scanned under two define sets is two builders; under one set, from two
    /// sources, one — the leaves name the same wires of each importer, which the applier
    /// resolves to the same sources.
    func test_twoDefineSetsAreTwoBuildersAndOneSetFromTwoSourcesIsOne() throws {
        func builderIdentities(source: String, defines: [String]) throws -> [String: String] {
            let output = try preprocessor().process(input: try preprocessorInput(source: source, settings: explicitSettings, extra: [
                ClangPreprocessor.moduleScan: [ClangPreprocessor.moduleScanWire: try scanValue(defines: defines)],
            ]))
            let table = try GraphSpecTable(trees: [ClangPreprocessor.precompiledModules:
                                                    try XCTUnwrap(output.inputWireSpecs[ClangPreprocessor.precompiledModules])])
            return (table.inputWireSpecs[ClangPreprocessor.precompiledModules] ?? [:]).mapValues(\.identity)
        }
        let first = try builderIdentities(source: "input:/app/Main.m", defines: ["FEATURE_X"])
        let second = try builderIdentities(source: "input:/app/Other.m", defines: ["FEATURE_X"])
        let otherDefines = try builderIdentities(source: "input:/app/Main.m", defines: ["DEBUG=1"])
        XCTAssertEqual(first, second)
        for name in ["A", "Foundation"] {
            XCTAssertNotEqual(first[name], otherDefines[name], name)
        }
    }

    /// The scan's command keeps its module cache inside the sandbox, as the preprocessor's
    /// does: given none, libclang falls back to the user's cache folder, outside every
    /// sandbox and shared by every scan.
    func test_theScansModuleCacheIsInsideTheSandbox() throws {
        let configuration = try ClangPreprocessorConfiguration(properties: [
            "toolDescriptor.name": "clang", "toolDescriptor.version": "test-clang", "toolDescriptor.platform": "macOS",
            "toolDescriptor.architecture": "arm64", "target": "arm64-apple-macos14.0", "cStandard": "c17",
            "modules": "true", "explicitModules": "true",
        ])
        let command = try ClangPreprocessor.command(configuration: configuration,
                                                    sourceFile: FileNameAndContent(filePath: "input:/app/Main.m", hash: ""),
                                                    headerFiles: [], headerFolderPaths: [],
                                                    placed: ClangPreprocessor.PlacedHeaders(), loading: .scanned)
        let cachePaths = command.arguments.filter { $0.hasPrefix("-fmodules-cache-path=") }
        XCTAssertEqual(cachePaths, ["-fmodules-cache-path=\(ToolSandbox.derivedStateFolderName)/clang-module-cache"],
                       "\(command.arguments)")
        XCTAssertTrue(cachePaths.allSatisfy { !$0.dropFirst("-fmodules-cache-path=".count).hasPrefix("/") })
    }

    /// A scan whose modules import each other in a circle fails the preprocess naming the
    /// circle, where the builders' specs would recurse until the stack ran out.
    func test_aDependencyCycleInTheScanFailsNamingIt() throws {
        let scan = ClangModuleScan(imports: ["A"], modules: [
            .init(name: "A", moduleMap: "modules/A/module.modulemap", arguments: ["-cc1"], dependencies: ["B"], inputFiles: []),
            .init(name: "B", moduleMap: "modules/B/module.modulemap", arguments: ["-cc1"], dependencies: ["A"], inputFiles: []),
        ], textualFiles: [])
        XCTAssertThrowsError(try preprocessor().process(input: try preprocessorInput(settings: explicitSettings, extra: [
            ClangPreprocessor.moduleScan: [ClangPreprocessor.moduleScanWire: .value(try scan.toJSON().intern())],
        ]))) { error in
            XCTAssertEqual(error as? ClangModuleError, .dependencyCycle(chain: ["A", "B", "A"]))
        }
    }

    /// A path whose links lead round in a circle fails naming it, rather than publish the
    /// files reached so far.
    func test_aLinkCycleInATreeFailsNamingThePath() {
        let manifest = TreeManifest(entries: [
            TreeManifestEntry(path: "Kit.framework/Headers", symbolicLinkTarget: "Other"),
            TreeManifestEntry(path: "Kit.framework/Other", symbolicLinkTarget: "Headers"),
        ])
        XCTAssertThrowsError(try manifest.entries(reaching: ["frameworks/Kit.framework/Headers/Kit.h"], under: "frameworks")) { error in
            XCTAssertEqual(error as? TreeManifest.SubsetError,
                           .linksDoNotEnd(path: "frameworks/Kit.framework/Headers/Kit.h", under: "frameworks",
                                          steps: TreeManifest.subsetLinkStepLimit))
        }
    }

    /// A tree that no longer holds a file a module reads fails as this package's error, as
    /// a report classifies a module build's failure, not as the shared subset's.
    func test_aFileMissingFromItsTreeIsTheModuleBuildsError() throws {
        let files = try ClangModuleFiles(thisNode: NodeRecord(id: 5, kind: ClangModuleFiles.kind, properties: [
            ClangModuleFiles.underProperty: "modules", ClangModuleFiles.pathsProperty: try ["modules/A/Gone.h"].toJSON(),
        ]))
        XCTAssertThrowsError(try files.process(input: ProcessInput(inputValues: [
            ClangModuleFiles.tree: [ClangModuleFiles.treeWire: try tree(["A/A.h": ""])],
        ]))) { error in
            XCTAssertEqual(error as? ClangModuleError, .fileNotInTree(path: "modules/A/Gone.h", under: "modules"))
            guard case .unclassified(let type, _) = ErrorDocument.condition(of: error) else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(type, "ClangModuleError")
        }
    }

    /// The scanner's key holds the folders its scan's absolute paths may be in, read off
    /// this machine — the toolchain where clang is, the SDK by each of its names — so a scan
    /// naming them is never handed back where they are elsewhere.
    func test_theScannersKeyHoldsTheMachineRootsItAcceptsPathsIn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-toolchain-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let clang = folder.appendingPathComponent("Toolchain/usr/bin/clang")
        try FileManager.default.createDirectory(at: clang.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: clang)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: clang.path)
        let located = ToolDescriptor(name: "clang", version: "located-clang", platform: "macOS", architecture: "arm64",
                                     recursiveHash: nil)
        ToolRunnerRegistry.instance.registerTool(descriptor: located, toolExecutor: try LocalFileSystemTool(localPath: clang.path))

        let material = try XCTUnwrap(ClangModuleScanner.machineRootsCacheKeyMaterial(configuration: [
            "toolDescriptor.name": "clang", "toolDescriptor.version": "located-clang", "toolDescriptor.platform": "macOS",
            "toolDescriptor.architecture": "arm64", "sdkPath": "/SDK/MacOSX.sdk",
        ]))
        XCTAssertTrue(material.hasPrefix("machineRoots="), material)
        XCTAssertTrue(material.contains(folder.appendingPathComponent("Toolchain").path), material)
        XCTAssertTrue(material.contains("/SDK/MacOSX.sdk"), material)
    }

    /// A module reading a file the preprocessor makes itself — a link of the header map —
    /// has nothing to name it by, and says so.
    func test_aModuleReadingAFileWithNoSourceFailsNamingIt() throws {
        let scan = ClangModuleScan(imports: ["A"], modules: [
            .init(name: "A", moduleMap: "modules/A/module.modulemap", arguments: ["-cc1"], dependencies: [], inputFiles: ["header-map/App/Shared.h"]),
        ], textualFiles: [])
        XCTAssertThrowsError(try preprocessor().process(input: try preprocessorInput(settings: explicitSettings, extra: [
            ClangPreprocessor.moduleScan: [ClangPreprocessor.moduleScanWire: .value(try scan.toJSON().intern())],
        ]))) { error in
            XCTAssertEqual(error as? ClangModuleError, .moduleReadsAFileWithoutASource(module: "A", path: "header-map/App/Shared.h"))
        }
    }

    // MARK: - The compiler

    private func compilerInput(precompiled: NodeValue?, settings: [String: String]) throws -> ProcessInput {
        var configuration = """
            toolDescriptor.name=\(descriptor.name)
            toolDescriptor.version=\(descriptor.version)
            toolDescriptor.platform=\(descriptor.platform)
            toolDescriptor.architecture=\(descriptor.architecture)
            target=arm64-apple-macos14.0
            cStandard=c17
            """
        for (key, value) in settings.sorted(by: { $0.key < $1.key }) {
            configuration += "\n\(key)=\(value)"
        }
        var inputValues: [String: [String: NodeValue]] = [
            ClangCompiler.configuration: ["config": .value(try configuration.intern())],
            ClangCompiler.input:         ["input:/app/Main.m.p": .value(try "int x;".intern())],
            ClangCompiler.moduleTrees:   ["Chain": try tree(["A/module.modulemap": "module A {}"])],
        ]
        if let precompiled {
            inputValues[ClangCompiler.precompiledModules] = ["modules": precompiled]
        }
        return ProcessInput(inputValues: inputValues)
    }

    /// A tree on `precompiledModules`: the `.pcm` files placed and each a `-fmodule-file=`,
    /// `-fno-implicit-modules`, and neither a module cache, the module trees nor `defines`.
    func test_aCompileGivenPrecompiledModulesLoadsThemExplicitly() throws {
        let precompiled = try tree(["explicit-modules/A.pcm": "A", "explicit-modules/B.pcm": "B"])
        let settings = ["modules": "true", "objectiveCARC": "true", "sdkPath": "/SDK/MacOSX.sdk", "defines": "FEATURE_X"]
        let compiler = try ClangCompiler(thisNode: NodeRecord(id: 2, kind: ClangCompiler.kind))
        _ = try compiler.process(input: try compilerInput(precompiled: precompiled, settings: settings))

        let invocation = try XCTUnwrap(executor.invocations.last)
        XCTAssertEqual(invocation.arguments, [
            "-x", "objective-c", "-c", "-std=c17", "-fdebug-compilation-dir=/semel", "input:/app/Main.m.p",
            "-o", "input:/app/Main.m.p.o", "-target", "arm64-apple-macos14.0", "-isysroot", "/SDK/MacOSX.sdk",
            "-fobjc-arc", "-fmodules", "-fno-implicit-modules",
            "-fmodule-file=A=explicit-modules/A.pcm", "-fmodule-file=B=explicit-modules/B.pcm",
        ])
        XCTAssertEqual(invocation.inputFileNames, ["input:/app/Main.m.p", "explicit-modules/A.pcm", "explicit-modules/B.pcm"])
    }

    // MARK: - The implicit command lines, as they were

    /// A configuration that says nothing of `explicitModules` is explicit: the first pass
    /// asks for the scan, as it does when the setting says `true` (#276, milestone 4).
    func test_aConfigurationWithoutTheSettingIsExplicit() throws {
        var settings = explicitSettings
        settings["explicitModules"] = nil
        let output = try preprocessor().process(input: try preprocessorInput(settings: settings))

        XCTAssertTrue(executor.invocations.isEmpty, "\(executor.invocations.map(\.arguments))")
        XCTAssertEqual(output.inputWireSpecs[ClangPreprocessor.moduleScan]?[ClangPreprocessor.moduleScanWire]?.typeName,
                       "ClangModuleScanner")
    }

    /// With `explicitModules=false`, the preprocessor's command is what it was before #276,
    /// and its new port holds the empty file; no scan is asked for.
    func test_anImplicitPreprocessIsUnchanged() throws {
        executor.producedFiles["input:/app/Main.m.p"] = Array("int x;".utf8)
        var settings = explicitSettings
        settings["explicitModules"] = "false"
        settings["defines"] = "FEATURE_X"
        let output = try preprocessor().process(input: try preprocessorInput(settings: settings))

        XCTAssertEqual(executor.lastArguments, [
            "-E", "-x", "objective-c", "-I", "modules/A", "-I", "modules/B", "-I", ".", "-std=c17",
            "-isysroot", "/SDK/MacOSX.sdk", "-target", "arm64-apple-macos14.0", "-fobjc-arc", "-fmodules",
            "-fmodules-cache-path=.semel-derived/clang-module-cache", "-fmodule-name=App", "input:/app/Main.m",
            "-o", "input:/app/Main.m.p", "-DFEATURE_X",
        ])
        XCTAssertEqual(output.inputWireSpecs[ClangPreprocessor.moduleScan], [:])
        XCTAssertEqual(output.inputWireSpecs[ClangPreprocessor.precompiledModules], [:])
        XCTAssertEqual(try XCTUnwrap(output.outputValues[ClangPreprocessor.precompiledModules]).expectValue().resolve(), [])
    }

    /// An explicit setting on a C source changes nothing: only Objective-C loads modules.
    func test_aCSourceIsImplicitWhateverTheSetting() throws {
        executor.producedFiles["input:/app/plain.c.p"] = Array("int x;".utf8)
        let output = try preprocessor().process(input: try preprocessorInput(source: "input:/app/plain.c", settings: explicitSettings))
        XCTAssertFalse(executor.lastArguments.contains("-fmodules"))
        XCTAssertEqual(output.inputWireSpecs[ClangPreprocessor.moduleScan], [:])
        XCTAssertEqual(try XCTUnwrap(output.outputValues[ClangPreprocessor.precompiledModules]).expectValue().resolve(), [])
    }

    /// The empty file on `precompiledModules`, or no wire, is the compile as it was:
    /// the module cache, the defines, the module trees.
    func test_anImplicitCompileIsUnchanged() throws {
        let settings = ["modules": "true", "objectiveCARC": "true", "sdkPath": "/SDK/MacOSX.sdk", "defines": "FEATURE_X"]
        let expected = [
            "-x", "objective-c", "-c", "-std=c17", "-fdebug-compilation-dir=/semel", "input:/app/Main.m.p",
            "-o", "input:/app/Main.m.p.o", "-target", "arm64-apple-macos14.0", "-isysroot", "/SDK/MacOSX.sdk",
            "-fobjc-arc", "-fmodules", "-fmodules-cache-path=.semel-derived/clang-module-cache", "-DFEATURE_X",
            "-I", "modules/A",
        ]
        let compiler = try ClangCompiler(thisNode: NodeRecord(id: 2, kind: ClangCompiler.kind))
        _ = try compiler.process(input: try compilerInput(precompiled: nil, settings: settings))
        XCTAssertEqual(executor.lastArguments, expected)
        _ = try compiler.process(input: try compilerInput(precompiled: .value(try [UInt8]().intern()), settings: settings))
        XCTAssertEqual(executor.lastArguments, expected)
    }
}
