//
//  SwiftExplicitModulesTests.swift
//  SemelSwiftTests
//
//  Explicit clang modules for Swift's importer (#276, milestone 3), each node's part on its
//  own: the canonical form of a recorded `swiftc -scan-dependencies`, the scan's command, a
//  builder's command and what it refuses, the compile's passes and its explicit command, and
//  the implicit command as it was. A recording runner stands in for swiftc; the end-to-end
//  fixture `ModuleChainApp` runs the real one.
//

@testable import SemelSwift
import XCTest
import SemelNodeKit
import SemelDatabaseModels

final class SwiftExplicitModulesTests: SemelSwiftTestCase {

    private let descriptor = ToolDescriptor(name: "swiftc", version: "test-swiftc", platform: "macOS", architecture: "arm64",
                                            recursiveHash: nil)
    /// Made afresh for each test in `setUpWithError`.
    private var executor = RecordingToolRunner()

    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
    }

    // MARK: - A recorded scan

    /// What swiftc wrote for a module importing clang module B (which imports C) and
    /// Foundation, cut short, in a sandbox at `/private/tmp/box`: every path absolute, the
    /// sandbox's by both of its names. Lib is a Swift module with a textual interface and no
    /// compiled module; Foundation has the toolchain's prebuilt one; Kit is a binary module.
    private let recordedScan = """
        {"mainModuleName":"App","modules":[
        {"swift":"App"},{"modulePath":"App.swiftmodule","sourceFiles":["/private/tmp/box/input:/app/Main.swift"],
         "directDependencies":[{"clang":"B"},{"swift":"Foundation"}],"details":{"swift":{"commandLine":[]}}},
        {"clang":"B"},{"modulePath":".semel-derived/swift-module-cache/B-1Q2W.pcm",
         "sourceFiles":["/private/tmp/box/modules/B/module.modulemap","/tmp/box/modules/B/B.h",
                        "/private/tmp/box/modules/C/module.modulemap","/SDK/MacOSX.sdk/SDKSettings.json"],
         "directDependencies":[{"clang":"C"}],
         "details":{"clang":{"moduleMapPath":"/private/tmp/box/modules/B/module.modulemap","contextHash":"1Q2W",
          "commandLine":["-frontend","-emit-pcm","-module-name","B","-o",".semel-derived/swift-module-cache/B-1Q2W.pcm",
           "-direct-clang-cc1-module-build","/private/tmp/box/modules/B/module.modulemap","-sdk","/SDK/MacOSX.sdk",
           "-Xcc","-cc1","-Xcc","-working-directory","-Xcc","/private/tmp/box",
           "-Xcc","-fmodule-map-file=/private/tmp/box/modules/C/module.modulemap",
           "-Xcc","-resource-dir","-Xcc","/Toolchain/usr/lib/swift/clang",
           "-Xcc","-fmodule-file=C=.semel-derived/swift-module-cache/C-3E4R.pcm",
           "-Xcc","-I","-Xcc","/private/tmp/box/modules/C","-Xcc","-D","-Xcc","ROOT=/elsewhere",
           "-Xcc","-fdebug-compilation-dir","-Xcc","/private/tmp/box","-Xcc","-fmodules"]}}},
        {"clang":"C"},{"modulePath":".semel-derived/swift-module-cache/C-3E4R.pcm",
         "sourceFiles":["/private/tmp/box/modules/C/module.modulemap","/private/tmp/box/modules/C/C.h"],
         "directDependencies":[{"clang":"Darwin"}],
         "details":{"clang":{"moduleMapPath":"/private/tmp/box/modules/C/module.modulemap","contextHash":"3E4R",
          "commandLine":["-frontend","-emit-pcm","-module-name","C","-o",".semel-derived/swift-module-cache/C-3E4R.pcm",
           "-direct-clang-cc1-module-build","/private/tmp/box/modules/C/module.modulemap"]}}},
        {"clang":"Darwin"},{"modulePath":".semel-derived/swift-module-cache/Darwin-9O0P.pcm",
         "sourceFiles":["/SDK/MacOSX.sdk/usr/include/Darwin.modulemap"],"directDependencies":[],
         "details":{"clang":{"moduleMapPath":"/SDK/MacOSX.sdk/usr/include/Darwin.modulemap","contextHash":"9O0P",
          "commandLine":["-frontend","-emit-pcm","-module-name","Darwin","-o",".semel-derived/swift-module-cache/Darwin-9O0P.pcm"]}}},
        {"swift":"Foundation"},{"modulePath":".semel-derived/swift-module-cache/Foundation-5T6Y.swiftmodule",
         "details":{"swift":{"moduleInterfacePath":"/SDK/MacOSX.sdk/Foundation.swiftinterface",
          "compiledModuleCandidates":["/Toolchain/usr/lib/swift/macosx/prebuilt-modules/Foundation.swiftmodule"]}}},
        {"swiftPrebuiltExternal":"Kit"},{"modulePath":"/private/tmp/box/modules/Kit.swiftmodule",
         "details":{"swiftPrebuiltExternal":{"compiledModulePath":"/private/tmp/box/modules/Kit.swiftmodule"}}}
        LIB]}
        """

    private let interfaceOnlyLib = """
        ,{"swift":"Lib"},{"modulePath":".semel-derived/swift-module-cache/Lib-7U8I.swiftmodule",
         "details":{"swift":{"moduleInterfacePath":"/private/tmp/box/frameworks/Lib.framework/Lib.swiftinterface",
          "compiledModuleCandidates":[]}}}
        """

    private func canonical(_ text: String, roots: [String] = ["/SDK/MacOSX.sdk", "/Toolchain"]) throws -> SwiftModuleScan {
        let raw = try JSONDecoder().decode(SwiftModuleScan.Raw.self, from: Data(text.utf8))
        return try SwiftModuleScan(raw: raw, sdkPath: "/SDK/MacOSX.sdk", sandboxPaths: ["/private/tmp/box", "/tmp/box"],
                                   machineRoots: roots)
    }

    /// Paths below the sandbox, by either of its names, made relative; every `.pcm` is
    /// `explicit-modules/<Name>.pcm`; no working directory; the compilation directories
    /// `/semel` and the module's home the working directory, so the `.pcm` names no sandbox.
    /// The SDK's and the toolchain's files are left out of what a builder is given.
    func test_aRecordedScansCommandsAreMadeCanonical() throws {
        let scan = try canonical(recordedScan.replacingOccurrences(of: "LIB", with: ""))
        let moduleB = try XCTUnwrap(scan.module(named: "B"))
        XCTAssertEqual(moduleB.arguments, [
            "-frontend", "-emit-pcm", "-module-name", "B", "-o", "explicit-modules/B.pcm",
            "-direct-clang-cc1-module-build", "modules/B/module.modulemap", "-sdk", "/SDK/MacOSX.sdk",
            "-Xcc", "-cc1", "-Xcc", "-fmodule-map-file=modules/C/module.modulemap",
            "-Xcc", "-resource-dir", "-Xcc", "/Toolchain/usr/lib/swift/clang",
            "-Xcc", "-fmodule-file=C=explicit-modules/C.pcm",
            "-Xcc", "-I", "-Xcc", "modules/C", "-Xcc", "-D", "-Xcc", "ROOT=/elsewhere", "-Xcc", "-fmodules",
            "-Xcc", "-fmodules-embed-all-files", "-Xcc", "-fmodule-file-home-is-cwd",
            "-Xcc", "-fdebug-compilation-dir=/semel", "-Xcc", "-fcoverage-compilation-dir=/semel",
            // The SDK's map of a module below it, so its relative umbrella is the SDK's.
            "-Xcc", "-fmodule-map-file=/SDK/MacOSX.sdk/usr/include/Darwin.modulemap",
        ])
        XCTAssertEqual(moduleB.inputFiles, ["modules/B/B.h", "modules/B/module.modulemap", "modules/C/module.modulemap"])
        XCTAssertEqual(moduleB.moduleMap, "modules/B/module.modulemap")
        XCTAssertEqual(moduleB.dependencies, ["C"])
        XCTAssertEqual(scan.modules.map(\.name), ["B", "C", "Darwin"])
        XCTAssertEqual(try XCTUnwrap(scan.module(named: "C")).arguments.suffix(2),
                       ["-Xcc", "-fmodule-map-file=/SDK/MacOSX.sdk/usr/include/Darwin.modulemap"])
        XCTAssertEqual(try XCTUnwrap(scan.module(named: "Darwin")).inputFiles, [])
        XCTAssertEqual(scan.roots, ["B"])
        XCTAssertEqual(scan.sdkPath, "/SDK/MacOSX.sdk")
        // Foundation has a compiled module to load, and Kit is one: neither is built.
        XCTAssertEqual(scan.interfaceModules, [])
    }

    /// A header a module map reaches through `..` — `header "../OKOwner.h"` — is the file the
    /// compile placed, so the builder is given it: swiftc names it by the path it walked.
    func test_aPathThroughDotDotIsTheFileItNames() throws {
        let text = recordedScan.replacingOccurrences(of: "LIB", with: "")
            .replacingOccurrences(of: "\"/private/tmp/box/modules/C/C.h\"", with: "\"/private/tmp/box/modules/C/include/../C.h\"")
        XCTAssertEqual(try XCTUnwrap(try canonical(text).module(named: "C")).inputFiles,
                       ["modules/C/C.h", "modules/C/module.modulemap"])
    }

    /// A Swift module with a textual interface and no compiled module beside it is named,
    /// for the compile to stay implicit.
    func test_aModuleBuiltFromItsInterfaceIsNamed() throws {
        let scan = try canonical(recordedScan.replacingOccurrences(of: "LIB", with: interfaceOnlyLib))
        XCTAssertEqual(scan.interfaceModules, ["Lib"])
    }

    /// A file outside the sandbox that is not the machine's, read by a module or named on
    /// its command, is an error naming it; a dependency the scan does not describe too.
    func test_aPathOutsideTheSandboxAndTheMachineFailsNamingIt() throws {
        let read = recordedScan.replacingOccurrences(of: "LIB", with: "")
            .replacingOccurrences(of: "\"/private/tmp/box/modules/C/C.h\"", with: "\"/usr/local/include/C.h\"")
        XCTAssertThrowsError(try canonical(read)) { error in
            XCTAssertEqual(error as? SwiftModuleError, .pathOutsideSandbox(path: "/usr/local/include/C.h", module: "C"))
        }
        let named = recordedScan.replacingOccurrences(of: "LIB", with: "")
            .replacingOccurrences(of: "\"/Toolchain/usr/lib/swift/clang\"", with: "\"/opt/clang\"")
        XCTAssertThrowsError(try canonical(named)) { error in
            XCTAssertEqual(error as? SwiftModuleError, .pathOutsideSandbox(path: "/opt/clang", module: "B"))
        }
        let unscanned = recordedScan.replacingOccurrences(of: "LIB", with: "")
            .replacingOccurrences(of: "\"directDependencies\":[],", with: "\"directDependencies\":[{\"clang\":\"D\"}],")
        XCTAssertThrowsError(try canonical(unscanned)) { error in
            XCTAssertEqual(error as? SwiftModuleError, .dependencyNotScanned(module: "Darwin", dependency: "D"))
        }
    }

    /// The SDK by every name, the platform's folder it is in, and the toolchain.
    func test_theMachineRootsAreTheSDKThePlatformAndTheToolchain() {
        let roots = SwiftModuleScan.machineRoots(sdkPath: "/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
                                                 swiftcPath: "/Developer/Toolchains/Default.xctoolchain/usr/bin/swiftc")
        XCTAssertTrue(roots.contains("/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"), "\(roots)")
        XCTAssertTrue(roots.contains("/Developer/Platforms/MacOSX.platform/Developer/Library/Frameworks"), "\(roots)")
        XCTAssertFalse(roots.contains("/Developer/Platforms/MacOSX.platform/Developer"), "\(roots)")
        XCTAssertTrue(roots.contains("/Developer/Toolchains/Default.xctoolchain"), "\(roots)")
        // A platform the toolchain's fingerprint does not walk gives nothing of its own.
        let elsewhere = SwiftModuleScan.machineRoots(sdkPath: "/Other/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk",
                                                     swiftcPath: "/Developer/Toolchains/Default.xctoolchain/usr/bin/swiftc")
        XCTAssertFalse(elsewhere.contains { $0.hasPrefix("/Other/Platforms/MacOSX.platform/Developer/Library") }, "\(elsewhere)")
    }

    // MARK: - What the keys cover of the machine

    /// A fixture developer folder: a toolchain with a swiftc, its prebuilt modules for the
    /// Mac, and the Mac platform with its SDK and its testing frameworks.
    private struct DeveloperFixture {
        let root: URL
        var swiftc: URL { root.appendingPathComponent("Toolchains/Default.xctoolchain/usr/bin/swiftc") }
        var sdk: URL { root.appendingPathComponent("Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk") }
        var prebuilt: URL { root.appendingPathComponent("Toolchains/Default.xctoolchain/usr/lib/swift/macosx/prebuilt-modules") }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("semel-developer-\(UUID().uuidString)/Developer")
            try write("#!/bin/sh\n", to: swiftc)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swiftc.path)
            try write("{}", to: sdk.appendingPathComponent("SDKSettings.json"))
            try write("module XCTest {}", to: root.appendingPathComponent(
                "Platforms/MacOSX.platform/Developer/Library/Frameworks/XCTest.framework/Modules/module.modulemap"))
            try write("swiftmodule", to: prebuilt.appendingPathComponent("27.2/Foundation.swiftmodule/arm64e-apple-macos.swiftmodule"))
        }

        func write(_ text: String, to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
        }
    }

    /// Of the platform's `Developer` folder, a scan accepts only what swiftc's fingerprint
    /// walks — which both the scanner's key and every builder's carry, through the swiftc
    /// they name — so a file it accepts there that changes moves both keys. A file it does
    /// not accept fails the scan, naming it.
    func test_whatAScanAcceptsOfThePlatformIsInSwiftcsFingerprint() throws {
        let fixture = try DeveloperFixture()
        defer { fixture.remove() }
        let platform = fixture.root.appendingPathComponent("Platforms/MacOSX.platform").path
        let roots = SwiftModuleScan.machineRoots(sdkPath: fixture.sdk.path, swiftcPath: fixture.swiftc.path)
        let platformRoots = roots.filter { $0.hasPrefix(platform + "/") && !$0.hasPrefix(fixture.sdk.path) }
        XCTAssertFalse(platformRoots.isEmpty, "\(roots)")
        for (index, folder) in platformRoots.enumerated() {
            let before = SwiftCompilerPlugins.fingerprint(ofToolAt: fixture.swiftc.path)
            let file = URL(fileURLWithPath: folder).appendingPathComponent("Added\(index).h")
            try fixture.write("int added\(index);", to: file)
            XCTAssertNotEqual(SwiftCompilerPlugins.fingerprint(ofToolAt: fixture.swiftc.path), before,
                              "a file added under \(folder), which a scan accepts, moves no fingerprint")
        }

        let raw = try JSONDecoder().decode(SwiftModuleScan.Raw.self, from: Data(recordedScan.replacingOccurrences(of: "LIB", with: "")
            .replacingOccurrences(of: "\"/private/tmp/box/modules/C/C.h\"",
                                  with: "\"\(platform)/Developer/usr/include/Elsewhere.h\"").utf8))
        XCTAssertThrowsError(try SwiftModuleScan(raw: raw, sdkPath: fixture.sdk.path, sandboxPaths: ["/private/tmp/box", "/tmp/box"],
                                                 machineRoots: roots + ["/SDK/MacOSX.sdk", "/Toolchain"])) { error in
            XCTAssertEqual(error as? SwiftModuleError,
                           .pathOutsideSandbox(path: "\(platform)/Developer/usr/include/Elsewhere.h", module: "C"))
        }
    }

    /// The toolchain's prebuilt modules for the SDK are in the scanner's key and in an
    /// explicit compile's: a module there that changes moves both. An implicit compile keys
    /// as it did.
    func test_thePrebuiltModulesAreInTheScannersKeyAndTheExplicitCompiles() throws {
        let fixture = try DeveloperFixture()
        defer { fixture.remove() }
        let located = ToolDescriptor(name: "swiftc", version: "located-swiftc", platform: "macOS", architecture: "arm64",
                                     recursiveHash: nil)
        ToolRunnerRegistry.instance.registerTool(descriptor: located, toolExecutor: try LocalFileSystemTool(localPath: fixture.swiftc.path))
        // The SDK's walk without its memo, so an edit is seen within one process; the real
        // SDK the configuration resolves to is left out of it.
        let saved = sdkFingerprintProvider
        defer { sdkFingerprintProvider = saved }
        let fixturePath = fixture.root.path
        sdkFingerprintProvider = { path in
            path.hasPrefix(fixturePath) ? sdkContentFingerprint(ofDirectory: URL(fileURLWithPath: path)) : "the-sdk"
        }
        func keys(explicit: Bool) throws -> (scanner: String, compile: String) {
            let configuration = ["toolDescriptor.name=swiftc", "toolDescriptor.version=located-swiftc", "toolDescriptor.platform=macOS",
                                 "toolDescriptor.architecture=arm64", "moduleName=App", "sdk=macosx",
                                 "explicitModules=\(explicit)"].joined(separator: "\n")
            let input = ProcessInput(inputValues: [SwiftCompiler.configuration: ["config": .value(try configuration.intern())]])
            let scanner = try SwiftModuleScanner(thisNode: NodeRecord(id: 4, kind: SwiftModuleScanner.kind))
            return (try XCTUnwrap(try scanner.cacheKeyMaterial(input: input)),
                    try XCTUnwrap(try compiler().cacheKeyMaterial(input: input)))
        }
        let before = try keys(explicit: true)
        let implicitBefore = try keys(explicit: false)
        XCTAssertTrue(before.scanner.contains("prebuiltModules="), before.scanner)
        XCTAssertTrue(before.compile.contains("prebuiltModules="), before.compile)
        XCTAssertFalse(implicitBefore.compile.contains("prebuiltModules="), implicitBefore.compile)

        try fixture.write("another swiftmodule", to: fixture.prebuilt.appendingPathComponent(
            "27.2/Foundation.swiftmodule/arm64e-apple-macos.swiftmodule"))
        let after = try keys(explicit: true)
        XCTAssertNotEqual(after.scanner, before.scanner)
        XCTAssertNotEqual(after.compile, before.compile)
        XCTAssertEqual(try keys(explicit: false).compile, implicitBefore.compile)
    }

    /// A tree that no longer holds a file a module reads fails as this package's error, as
    /// a report classifies a module build's failure, not as the shared subset's.
    func test_aFileMissingFromItsTreeIsTheModuleBuildsError() throws {
        let files = try SwiftModuleFiles(thisNode: NodeRecord(id: 5, kind: SwiftModuleFiles.kind, properties: [
            SwiftModuleFiles.underProperty: "modules", SwiftModuleFiles.pathsProperty: try ["modules/B/Gone.h"].toJSON(),
        ]))
        XCTAssertThrowsError(try files.process(input: ProcessInput(inputValues: [
            SwiftModuleFiles.tree: [SwiftModuleFiles.treeWire: try tree(["B/B.h": ""])],
        ]))) { error in
            XCTAssertEqual(error as? SwiftModuleError, .fileNotInTree(path: "modules/B/Gone.h", under: "modules"))
            guard case .unclassified(let type, let description) = ErrorDocument.condition(of: error) else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(type, "SwiftModuleError")
            XCTAssertEqual(description, "a module reads modules/B/Gone.h, which the tree laid under 'modules' does not hold")
        }
    }

    // MARK: - The scan's command

    private func configurationText(_ settings: [String: String]) -> String {
        var lines = ["toolDescriptor.name=\(descriptor.name)", "toolDescriptor.version=\(descriptor.version)",
                     "toolDescriptor.platform=\(descriptor.platform)", "toolDescriptor.architecture=\(descriptor.architecture)",
                     "moduleName=App", "target=arm64-apple-macos15.0", "sdkFingerprint=fingerprint-of-the-sdk"]
        for (key, value) in settings.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key)=\(value)")
        }
        return lines.joined(separator: "\n")
    }

    private func tree(_ files: [String: String]) throws -> NodeValue {
        let entries = try files.map { TreeManifestEntry(path: $0.key, hash: try $0.value.intern(), mode: FileMetadata.defaultMode) }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    /// The scan runs the compile's command with its modules implicit: `-scan-dependencies`
    /// for `-c`, the module cache inside the sandbox — given none, swiftc's scanner keeps one
    /// in the user's cache folder, outside every sandbox — and no output but the scan.
    func test_theScanRunsTheCompilesCommandWithItsModuleCacheInTheSandbox() throws {
        let input = ProcessInput(inputValues: [
            SwiftCompiler.configuration:    ["config": .value(try configurationText(["optimisationLevel": "none"]).intern())],
            SwiftCompiler.inputSourceFiles: ["input:/app/Main.swift": .value(try "import B".intern())],
            SwiftCompiler.inputModuleTrees: ["Chain": try tree(["B/module.modulemap": "module B {}", "B/B.h": ""])],
            SwiftCompiler.bridgingHeader:   [:],
        ])
        let command = try SwiftModuleScanner.command(inputs: try SwiftCompiler.SwiftCompilerInputs(input: input))
        let arguments = command.arguments
        XCTAssertEqual(arguments.first, "-scan-dependencies")
        XCTAssertEqual(Array(arguments.suffix(2)), ["-o", SwiftModuleScanner.scanFileName])
        let cache = try XCTUnwrap(arguments.firstIndex(of: "-module-cache-path"))
        XCTAssertEqual(arguments[cache + 1], ".semel-derived/swift-module-cache")
        for flag in ["-c", "-emit-module", "-enable-batch-mode", "-fno-implicit-modules", "-disable-building-interface"] {
            XCTAssertFalse(arguments.contains(flag), "\(flag) in \(arguments)")
        }
        for flag in ["-Onone", "-whole-module-optimization", "-disable-bridging-pch", "-I", "modules/B", "input:/app/Main.swift",
                     "-module-name", "App"] {
            XCTAssertTrue(arguments.contains(flag), "\(flag) not in \(arguments)")
        }
        XCTAssertEqual(command.inputFiles.map(\.filePath), ["input:/app/Main.swift", "modules/B/B.h", "modules/B/module.modulemap"])
    }

    // MARK: - The builder

    private func builder(module: String = "B", arguments: [String]) throws -> SwiftClangModuleBuilder {
        try SwiftClangModuleBuilder(thisNode: NodeRecord(id: 3, kind: SwiftClangModuleBuilder.kind, properties: [
            SwiftClangModuleBuilder.moduleProperty:    module,
            SwiftClangModuleBuilder.argumentsProperty: try arguments.toJSON(),
            "toolDescriptor.name":         descriptor.name,
            "toolDescriptor.version":      descriptor.version,
            "toolDescriptor.platform":     descriptor.platform,
            "toolDescriptor.architecture": descriptor.architecture,
            SwiftClangModuleBuilder.sdkProperty:     "macosx",
            SwiftClangModuleBuilder.sdkPathProperty: "/SDK/MacOSX.sdk",
        ]))
    }

    /// swiftc runs the command as the scan gave it, over the files at the compile's paths
    /// and the dependencies' closures, and the closure published is theirs with this one's.
    func test_theBuilderRunsSwiftcWithItsCommandOverItsFilesAndItsDependenciesClosures() throws {
        executor.producedFiles["explicit-modules/B.pcm"] = Array("B's module".utf8)
        let arguments = ["-frontend", "-emit-pcm", "-module-name", "B", "-o", "explicit-modules/B.pcm"]
        let output = try builder(arguments: arguments).process(input: ProcessInput(inputValues: [
            SwiftClangModuleBuilder.trees:   ["moduleTrees Chain": try tree(["modules/B/module.modulemap": "module B {}"])],
            SwiftClangModuleBuilder.files:   ["system/module.modulemap": .value(try "module S {}".intern())],
            SwiftClangModuleBuilder.modules: ["C": try tree(["explicit-modules/C.pcm": "C"])],
        ]))

        let invocation = try XCTUnwrap(executor.invocations.last)
        XCTAssertEqual(invocation.arguments, arguments)
        XCTAssertEqual(invocation.expectedOutputFileNames, ["explicit-modules/B.pcm"])
        XCTAssertEqual(invocation.inputFileNames, ["modules/B/module.modulemap", "system/module.modulemap", "explicit-modules/C.pcm"])
        let closure: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[SwiftClangModuleBuilder.closure]).expectValue().resolveAsString())
        XCTAssertEqual(closure.entries.map(\.path), ["explicit-modules/B.pcm", "explicit-modules/C.pcm"])
    }

    /// A `.pcm` naming the folder it was built in is refused on both ports.
    func test_aModuleNamingItsSandboxIsRefused() throws {
        executor.producedFiles["explicit-modules/B.pcm"] = Array("CPCH /tmp/recording-tool-sandbox/modules/B/B.h".utf8)
        let output = try builder(arguments: ["-frontend", "-o", "explicit-modules/B.pcm"]).process(input: ProcessInput(inputValues: [:]))
        for port in [SwiftClangModuleBuilder.module, SwiftClangModuleBuilder.closure] {
            let document = try XCTUnwrap(output.outputValues[port]?.errorDocument, "\(port) is not refused")
            guard case .engine(.toolOutputNamesItsSandbox(let tool, let file)) = document.diagnostic else {
                return XCTFail("\(document)")
            }
            XCTAssertEqual(tool, "swiftc")
            XCTAssertEqual(file, "explicit-modules/B.pcm")
        }
    }

    // MARK: - The compile's passes

    private func compileInput(settings: [String: String], moduleName: String = "App",
                              extra: [String: [String: NodeValue]] = [:]) throws -> ProcessInput {
        let folder = FolderManifest(baseFolderPath: "input:/app",
                                    entries: [.init(name: "Main.swift", isFolder: false, isPinned: true)])
        let configuration = configurationText(settings).replacingOccurrences(of: "moduleName=App", with: "moduleName=\(moduleName)")
        var inputValues: [String: [String: NodeValue]] = [
            SwiftCompiler.configuration:         ["config": .value(try configuration.intern())],
            SwiftCompiler.inputFolder:           ["folder0": .value(try folder.toJSON().intern())],
            SwiftCompiler.inputFolderTrees:      ["input:/app": .value(try FolderSubtreeManifest.folding(
                                                      at: "input:/app", listings: ["input:/app": folder.entries]).toJSON().intern())],
            SwiftCompiler.inputSourceFiles:      ["input:/app/Main.swift": .value(try "import B".intern())],
            SwiftCompiler.inputModuleTrees:      ["Chain": try tree(["B/module.modulemap": "module B {}", "B/B.h": "",
                                                                     "C/module.modulemap": "module C {}", "C/C.h": ""])],
            SwiftCompiler.inputModuleMapFolders: ["system": .value(try FolderManifest(
                                                      baseFolderPath: "input:/system",
                                                      entries: [.init(name: "module.modulemap", isFolder: false, isPinned: true)])
                                                      .toJSON().intern())],
            SwiftCompiler.inputModuleMapFiles:   ["system/module.modulemap": .value(try "module S {}".intern())],
            SwiftCompiler.bridgingHeader:        [:],
        ]
        inputValues.merge(extra) { _, new in new }
        return ProcessInput(inputValues: inputValues)
    }

    /// B imports C and, with `systemLibrary`, S, a system library's map a walk found;
    /// Foundation is the SDK's.
    private func scanValue(defines: [String] = [], interfaceModules: [String] = [],
                           systemLibrary: Bool = true) throws -> NodeValue {
        let defineArguments = defines.flatMap { ["-Xcc", "-D", "-Xcc", $0] }
        let system: [SwiftModuleScan.Module] = systemLibrary
            ? [.init(name: "S", moduleMap: "system/module.modulemap",
                     arguments: ["-frontend", "-o", "explicit-modules/S.pcm"] + defineArguments, dependencies: [],
                     inputFiles: ["system/module.modulemap"])]
            : []
        let scan = SwiftModuleScan(sdkPath: "/SDK/MacOSX.sdk", modules: [
            .init(name: "B", moduleMap: "modules/B/module.modulemap",
                  arguments: ["-frontend", "-o", "explicit-modules/B.pcm"] + defineArguments,
                  dependencies: ["C", "Foundation"] + system.map(\.name),
                  inputFiles: ["modules/B/B.h", "modules/B/module.modulemap"]),
            .init(name: "C", moduleMap: "modules/C/module.modulemap",
                  arguments: ["-frontend", "-o", "explicit-modules/C.pcm"] + defineArguments, dependencies: [],
                  inputFiles: ["modules/C/C.h", "modules/C/module.modulemap"]),
            .init(name: "Foundation", moduleMap: "/SDK/MacOSX.sdk/Foundation.framework/Modules/module.modulemap",
                  arguments: ["-frontend", "-o", "explicit-modules/Foundation.pcm"] + defineArguments, dependencies: [],
                  inputFiles: []),
        ] + system, interfaceModules: interfaceModules)
        return .value(try scan.toJSON().intern())
    }

    private func compiler() throws -> SwiftCompiler {
        try SwiftCompiler(thisNode: NodeRecord(id: 1, kind: SwiftCompiler.kind))
    }

    private let explicitSettings = ["explicitModules": "true"]

    /// With every source in, the first pass asks for the scan, wired as the compile is, and
    /// compiles nothing.
    func test_anExplicitCompileAsksForItsScanFirstAndRunsNothing() throws {
        let input = try compileInput(settings: explicitSettings)
        let output = try compiler().process(input: input)

        XCTAssertTrue(executor.invocations.isEmpty, "\(executor.invocations.map(\.arguments))")
        let scanSpec = try XCTUnwrap(output.inputWireSpecs[SwiftCompiler.moduleScan]?[SwiftCompiler.moduleScanWire])
        XCTAssertEqual(scanSpec.typeName, "SwiftModuleScanner")
        XCTAssertEqual(scanSpec.outputPort, SwiftModuleScanner.scan)
        XCTAssertEqual(Set(scanSpec.inputs.map(\.portName)),
                       [SwiftCompiler.configuration, SwiftCompiler.inputModuleTrees, SwiftCompiler.inputSourceFiles,
                        SwiftCompiler.inputModuleMapFiles])
        let trees = try XCTUnwrap(scanSpec.inputs.first { $0.portName == SwiftCompiler.inputModuleTrees })
        XCTAssertEqual(trees.wires.first?.node, input.source(ofWire: "Chain", onPort: SwiftCompiler.inputModuleTrees))
        // The files the compile's walks demanded, by the same names.
        let sources = try XCTUnwrap(scanSpec.inputs.first { $0.portName == SwiftCompiler.inputSourceFiles })
        XCTAssertEqual(sources.wires.map(\.name), ["input:/app/Main.swift"])
        XCTAssertEqual(sources.wires.first?.node, .staticFile(at: "input:/app/Main.swift"))
        let maps = try XCTUnwrap(scanSpec.inputs.first { $0.portName == SwiftCompiler.inputModuleMapFiles })
        XCTAssertEqual(maps.wires.first?.node, .staticFile(at: "input:/system/module.modulemap"))

        XCTAssertEqual(output.inputWireSpecs[SwiftCompiler.precompiledModules], [:])
        XCTAssertEqual(output.outputValues[SwiftCompiler.outputObject], .noValue(reason: .pending))
    }

    /// With the scan in, one builder per module no other imports, each read at its closure;
    /// a dependency's builder is inside its importer's spec; a module's files come from the
    /// tree that placed them, by the source of the compile's own wire, or from the file the
    /// compile demanded; the SDK's module reads nothing of the compile's.
    func test_withTheScanInItAsksForABuilderPerModuleNothingImports() throws {
        let input = try compileInput(settings: explicitSettings, extra: [
            SwiftCompiler.moduleScan: [SwiftCompiler.moduleScanWire: try scanValue()],
        ])
        let output = try compiler().process(input: input)

        XCTAssertTrue(executor.invocations.isEmpty)
        let builders = try XCTUnwrap(output.inputWireSpecs[SwiftCompiler.precompiledModules])
        XCTAssertEqual(Set(builders.keys), ["B"])
        let builderOfB = try XCTUnwrap(builders["B"])
        XCTAssertEqual(builderOfB.typeName, "SwiftClangModuleBuilder")
        XCTAssertEqual(builderOfB.outputPort, SwiftClangModuleBuilder.closure)
        let properties = Dictionary(uniqueKeysWithValues: builderOfB.properties.map { ($0.key, $0.value) })
        XCTAssertEqual(properties["module"], "B")
        XCTAssertEqual(try [String].fromJSON(try XCTUnwrap(properties["arguments"])), ["-frontend", "-o", "explicit-modules/B.pcm"])
        XCTAssertEqual(properties["toolDescriptor.version"], "test-swiftc")
        XCTAssertEqual(properties["sdk"], "macosx")
        XCTAssertEqual(properties["sdkPath"], "/SDK/MacOSX.sdk")
        XCTAssertEqual(properties["sdkFingerprint"], "fingerprint-of-the-sdk")

        let dependencies = try XCTUnwrap(builderOfB.inputs.first { $0.portName == SwiftClangModuleBuilder.modules })
        XCTAssertEqual(dependencies.wires.map(\.name), ["C", "Foundation", "S"])
        let trees = try XCTUnwrap(builderOfB.inputs.first { $0.portName == SwiftClangModuleBuilder.trees })
        let files = try XCTUnwrap(trees.wires.first?.node)
        XCTAssertEqual(files.typeName, "SwiftModuleFiles")
        XCTAssertEqual(files.inputs.first?.wires.first?.node, input.source(ofWire: "Chain", onPort: SwiftCompiler.inputModuleTrees))
        let filesProperties = Dictionary(uniqueKeysWithValues: files.properties.map { ($0.key, $0.value) })
        XCTAssertEqual(filesProperties["under"], "modules")
        // B's files and C's, which B's headers may name by path; S's map is the file the
        // compile demanded; Foundation's are the SDK's.
        XCTAssertEqual(try [String].fromJSON(try XCTUnwrap(filesProperties["paths"])),
                       ["modules/B/B.h", "modules/B/module.modulemap", "modules/C/C.h", "modules/C/module.modulemap"])
        let single = try XCTUnwrap(builderOfB.inputs.first { $0.portName == SwiftClangModuleBuilder.files })
        XCTAssertEqual(single.wires.map(\.name), ["system/module.modulemap"])
        XCTAssertEqual(single.wires.first?.node, .staticFile(at: "input:/system/module.modulemap"))

        let foundation = try XCTUnwrap(dependencies.wires.first { $0.name == "Foundation" }?.node)
        XCTAssertEqual(foundation.inputs, [])
        XCTAssertEqual(output.outputValues[SwiftCompiler.outputObject], .noValue(reason: .pending))
    }

    /// With every closure in: the compile loads every `.pcm` the scan names and no module
    /// built implicitly, its module cache kept for the SDK's prebuilt Swift modules; the
    /// closures' files are placed.
    func test_withEveryClosureInTheCompileIsExplicit() throws {
        executor.producedFiles["App.o"] = Array("object".utf8)
        let closure = try tree(["explicit-modules/B.pcm": "B", "explicit-modules/C.pcm": "C",
                                "explicit-modules/Foundation.pcm": "F", "explicit-modules/S.pcm": "S"])
        let output = try compiler().process(input: try compileInput(settings: explicitSettings, extra: [
            SwiftCompiler.moduleScan:         [SwiftCompiler.moduleScanWire: try scanValue()],
            SwiftCompiler.precompiledModules: ["B": closure],
        ]))

        let invocation = try XCTUnwrap(executor.invocations.last)
        let arguments = invocation.arguments
        let start = try XCTUnwrap(arguments.firstIndex(of: "-disable-building-interface"))
        XCTAssertEqual(Array(arguments[(start - 2)...(start + 18)]), [
            "-disable-bridging-pch", "-Xfrontend", "-disable-building-interface", "-Xcc", "-fno-implicit-modules",
            "-Xcc", "-fmodule-map-file=/SDK/MacOSX.sdk/Foundation.framework/Modules/module.modulemap",
            "-Xcc", "-fmodule-map-file=modules/B/module.modulemap", "-Xcc", "-fmodule-map-file=modules/C/module.modulemap",
            "-Xcc", "-fmodule-map-file=system/module.modulemap",
            "-Xcc", "-fmodule-file=B=explicit-modules/B.pcm", "-Xcc", "-fmodule-file=C=explicit-modules/C.pcm",
            "-Xcc", "-fmodule-file=Foundation=explicit-modules/Foundation.pcm", "-Xcc", "-fmodule-file=S=explicit-modules/S.pcm",
        ])
        XCTAssertTrue(arguments.contains(".semel-derived/swift-module-cache"), "\(arguments)")
        for path in ["explicit-modules/B.pcm", "explicit-modules/C.pcm", "explicit-modules/Foundation.pcm",
                     "explicit-modules/S.pcm", "modules/B/B.h"] {
            XCTAssertTrue(invocation.inputFileNames.contains(path), "\(path) is not placed: \(invocation.inputFileNames)")
        }
        XCTAssertEqual(try XCTUnwrap(output.outputValues[SwiftCompiler.outputObject]).expectValue().resolve(), Array("object".utf8))
    }

    /// A scan naming a Swift module built from its textual interface leaves the compile
    /// implicit, and its log says why: swiftc would build that module's clang modules
    /// implicitly whatever the compile says.
    func test_aModuleBuiltFromItsInterfaceLeavesTheCompileImplicit() throws {
        executor.producedFiles["App.o"] = Array("object".utf8)
        let output = try compiler().process(input: try compileInput(settings: explicitSettings, extra: [
            SwiftCompiler.moduleScan: [SwiftCompiler.moduleScanWire: try scanValue(interfaceModules: ["Lib"])],
        ]))

        XCTAssertEqual(output.inputWireSpecs[SwiftCompiler.precompiledModules], [:])
        XCTAssertFalse(executor.lastArguments.contains("-fno-implicit-modules"), "\(executor.lastArguments)")
        let log = try XCTUnwrap(output.outputValues[SwiftCompiler.infoLog]).expectValue().resolveAsString()
        XCTAssertTrue(log.contains("Lib would be built from a textual interface"), log)
    }

    /// A module scanned under two define sets is two builders; under one set, from two
    /// targets with other module names, one: the leaves name the same wires of each
    /// compile, which the applier resolves to the same sources.
    func test_twoDefineSetsAreTwoBuildersAndOneSetFromTwoTargetsIsOne() throws {
        func builderIdentities(moduleName: String, defines: [String]) throws -> [String: String] {
            let output = try compiler().process(input: try compileInput(settings: explicitSettings, moduleName: moduleName, extra: [
                SwiftCompiler.moduleScan: [SwiftCompiler.moduleScanWire: try scanValue(defines: defines, systemLibrary: false)],
            ]))
            let table = try GraphSpecTable(trees: [SwiftCompiler.precompiledModules:
                                                    try XCTUnwrap(output.inputWireSpecs[SwiftCompiler.precompiledModules])])
            return (table.inputWireSpecs[SwiftCompiler.precompiledModules] ?? [:]).mapValues(\.identity)
        }
        let first = try builderIdentities(moduleName: "App", defines: ["FEATURE_X"])
        let second = try builderIdentities(moduleName: "Widget", defines: ["FEATURE_X"])
        let otherDefines = try builderIdentities(moduleName: "App", defines: ["DEBUG=1"])
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first["B"], otherDefines["B"])
    }

    /// A scan whose modules import each other in a circle fails the compile naming the
    /// circle, where the builders' specs would recurse until the stack ran out.
    func test_aDependencyCycleInTheScanFailsNamingIt() throws {
        let scan = SwiftModuleScan(sdkPath: "/SDK/MacOSX.sdk", modules: [
            .init(name: "B", moduleMap: "modules/B/module.modulemap", arguments: ["-frontend"], dependencies: ["C"], inputFiles: []),
            .init(name: "C", moduleMap: "modules/C/module.modulemap", arguments: ["-frontend"], dependencies: ["B"], inputFiles: []),
            .init(name: "Top", moduleMap: "modules/B/module.modulemap", arguments: ["-frontend"], dependencies: ["B"], inputFiles: []),
        ], interfaceModules: [])
        let output = try compiler().process(input: try compileInput(settings: explicitSettings, extra: [
            SwiftCompiler.moduleScan: [SwiftCompiler.moduleScanWire: .value(try scan.toJSON().intern())],
        ]))
        let document = try XCTUnwrap(output.outputValues[SwiftCompiler.outputObject]?.errorDocument)
        XCTAssertTrue("\(document)".contains("B → C → B"), "\(document)")
        // The demand for the scan is kept, so the failure is the scan's to fix.
        XCTAssertNotNil(output.inputWireSpecs[SwiftCompiler.moduleScan]?[SwiftCompiler.moduleScanWire])
    }

    // MARK: - The implicit command, as it was

    /// A configuration that says nothing of `explicitModules` is explicit: the compile asks
    /// for its scan first and runs nothing, as it does when the setting says `true` (#276,
    /// milestone 4).
    func test_aConfigurationWithoutTheSettingIsExplicit() throws {
        let output = try compiler().process(input: try compileInput(settings: ["optimisationLevel": "none"]))

        XCTAssertTrue(executor.invocations.isEmpty, "\(executor.invocations.map(\.arguments))")
        XCTAssertEqual(output.inputWireSpecs[SwiftCompiler.moduleScan]?[SwiftCompiler.moduleScanWire]?.typeName, "SwiftModuleScanner")
    }

    /// With `explicitModules=false`, the compile's command is what it was before #276's
    /// third milestone, and it asks for no scan.
    func test_anImplicitCompileIsUnchanged() throws {
        executor.producedFiles["App.o"] = Array("object".utf8)
        let output = try compiler().process(input: try compileInput(settings: ["optimisationLevel": "none", "explicitModules": "false"]))

        let sdkPath = try XCTUnwrap(resolveSDKPath(sdk: "macosx"))
        XCTAssertEqual(executor.lastArguments, [
            "-sdk", sdkPath, "-target", "arm64-apple-macos15.0", "-module-name", "App", "-parse-as-library",
            "-c", "-whole-module-optimization", "-Onone", "-o", "App.o", "-emit-module", "-emit-module-path", "App.swiftmodule",
            "-file-compilation-dir", "/semel", "-Xfrontend", "-no-serialize-debugging-options",
            "-module-cache-path", ".semel-derived/swift-module-cache",
            "-I", "modules", "-I", "modules/B", "-I", "modules/C", "-I", "system", "input:/app/Main.swift",
        ])
        XCTAssertEqual(output.inputWireSpecs[SwiftCompiler.moduleScan], [:])
        XCTAssertEqual(output.inputWireSpecs[SwiftCompiler.precompiledModules], [:])
    }

    /// A value the setting does not take is an error naming the key, not a quiet `false`.
    func test_anUnknownSettingValueIsRefused() throws {
        XCTAssertThrowsError(try SwiftCompilerConfiguration(properties: [
            "toolDescriptor.name": "swiftc", "toolDescriptor.version": "test-swiftc", "toolDescriptor.platform": "macOS",
            "toolDescriptor.architecture": "arm64", "moduleName": "App", "explicitModules": "yes",
        ]))
    }
}
