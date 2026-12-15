//
//  SwiftCompilerCallGraphTests.swift
//  SemelSwiftTests
//
//  `callGraph=true` (B-172): the compiler writes an index store and publishes what the
//  module's code calls. These run the machine's swiftc — what the graph says is what the
//  index records, which only a real compile shows — and pin down what the walk relies on:
//  a closure's calls are its function's, a protocol requirement's witness overrides it, a
//  test class names `XCTestCase` among its bases, and the value is the same whichever
//  folder the sources were compiled in.
//

@testable import SemelSwift
import XCTest
import SemelNodeKit
import SemelDatabaseModels

final class SwiftCompilerCallGraphTests: SemelSwiftTestCase {

    private let descriptor = ToolDescriptor(name: "swiftc",
                                            version: "test-swiftc",
                                            platform: "macOS",
                                            architecture: "arm64",
                                            recursiveHash: nil)

    override func setUpWithError() throws {
        try super.setUpWithError()
        let swiftc = try XCTUnwrap(SwiftToolDiscovery.locate("swiftc"), "swiftc must be discoverable via xcrun")
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: try LocalFileSystemTool(localPath: swiftc))
    }

    // MARK: - The module

    private static let clockSource = """
        import Foundation

        public protocol Clock {
            func now() -> Date
        }

        public struct SystemClock: Clock {
            public init() {}
            public func now() -> Date { Date() }
        }

        """

    private static let stampSource = """
        import Foundation
        import XCTest

        final class Stamp {
            let clock: Clock
            let made = Date()

            init(clock: Clock) {
                self.clock = clock
            }

            func label() -> String {
                let values = [3, 1, 2].map { value in value + Int(clock.now().timeIntervalSince1970) }
                return "\\(shuffled(values))"
            }
        }

        private func shuffled(_ values: [Int]) -> [Int] {
            values.shuffled()
        }

        final class StampTests: XCTestCase {
            func testLabel() {
                XCTAssertFalse(Stamp(clock: SystemClock()).label().isEmpty)
            }
        }

        """

    private static let sources = ["Clock.swift": clockSource, "Stamp.swift": stampSource]

    // MARK: - Helpers

    /// Compiles `sources` as the module `Demo` from the folder `folder`, with `callGraph=true`
    /// unless `extraConfiguration` says otherwise.
    private func compile(_ sources: [String: String], folder: String,
                         configuration extraConfiguration: [String] = ["callGraph=true"]) throws -> ProcessOutput {
        let configuration = ([
            "toolDescriptor.name=\(descriptor.name)",
            "toolDescriptor.version=\(descriptor.version)",
            "toolDescriptor.platform=\(descriptor.platform)",
            "toolDescriptor.architecture=\(descriptor.architecture)",
            "moduleName=Demo",
            // Stamp.swift's test class imports XCTest, as a test bundle's target does.
            "findsTestingModules=true",
            // One compile, run here: an explicit one's scan and builds are SwiftExplicitModulesTests'.
            "explicitModules=false",
        ] + extraConfiguration).joined(separator: "\n")
        let entries = sources.keys.sorted().map { FolderManifestEntry(name: $0, isFolder: false, isPinned: true) }
        let listing = FolderManifest(baseFolderPath: folder, entries: entries)
        var sourceValues: [String: NodeValue] = [:]
        for (name, text) in sources {
            sourceValues["\(folder)/\(name)"] = .value(try text.intern())
        }
        let input = ProcessInput(inputValues: [
            SwiftCompiler.configuration:    ["config": .value(try configuration.intern())],
            SwiftCompiler.inputFolder:      ["folder0": .value(try listing.toJSON().intern())],
            SwiftCompiler.inputFolderTrees: [folder: .value(try FolderSubtreeManifest.folding(at: folder, listings: [folder: entries])
                                                                .toJSON().intern())],
            SwiftCompiler.inputSourceFiles: sourceValues,
            SwiftCompiler.bridgingHeader:   [:],
        ])
        return try SwiftCompiler(thisNode: NodeRecord(id: 1, kind: SwiftCompiler.kind)).process(input: input)
    }

    private func callGraph(_ output: ProcessOutput) throws -> SwiftCallGraph {
        let value = try XCTUnwrap(output.outputValues[SwiftCompiler.outputCallGraph])
        XCTAssertNil(value.errorDocument, "\(String(describing: value.errorDocument))")
        return try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
    }

    private func definition(_ graph: SwiftCallGraph, named qualifiedName: String) throws -> SwiftCallGraph.Definition {
        try XCTUnwrap(graph.definitions.first { $0.symbol.qualifiedName == qualifiedName },
                      "no \(qualifiedName) among \(graph.definitions.map(\.symbol.qualifiedName))")
    }

    // MARK: - The shipped list, against what a real index names

    /// A test class for each leaf, calling it the way a test does.
    private static let leavesSource = """
        import Foundation
        import Security
        import XCTest

        final class HeldTests: XCTestCase {
            func testHeld() throws {
                let id = UUID()
                let number = Int.random(in: 0..<10)
                let order = [1, 2, 3].shuffled()
                let defaults = UserDefaults(suiteName: "held")
                defaults?.set(number, forKey: "number")
                let folder = FileManager.default.temporaryDirectory
                let environment = ProcessInfo.processInfo.environment["HOME"]
                let data = try JSONEncoder().encode([id.uuidString, folder.path, environment ?? ""])
                XCTAssertFalse(data.isEmpty || order.isEmpty)
            }
        }

        final class WallClockTests: XCTestCase {
            func testNow() { XCTAssertGreaterThan(Date().timeIntervalSince1970, 0) }
        }

        final class ElapsedTests: XCTestCase {
            func testElapsed() { _ = ContinuousClock.now }
        }

        final class DispatchElapsedTests: XCTestCase {
            func testElapsed() { _ = DispatchTime.now() }
        }

        final class UptimeTests: XCTestCase {
            func testUptime() { XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime, 0) }
        }

        final class TrustTests: XCTestCase {
            func testTrust(_ trust: SecTrust) { _ = SecTrustEvaluateWithError(trust, nil) }
        }

        final class HostTests: XCTestCase {
            func testHost() { XCTAssertFalse(ProcessInfo.processInfo.hostName.isEmpty) }
        }

        final class ProcessIdentifierTests: XCTestCase {
            func testIdentifier() { XCTAssertGreaterThan(ProcessInfo.processInfo.processIdentifier, 0) }
        }

        final class OtherProgramTests: XCTestCase {
            func testRun() throws {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
                try process.run()
            }
        }

        final class AddressTests: XCTestCase {
            func testAddress() { _ = ObjectIdentifier(self).hashValue }
        }

        """

    /// Each leaf's class, walked with the shipped list alone: what the conditions hold is
    /// pure, the clock's readers are clock, and the host, the process, other programs and
    /// addresses are ambient. The names are the index's, so this fails when a toolchain
    /// names a leaf otherwise than the list does.
    func test_theShippedListDecidesEachLeafAsTheIndexNamesIt() throws {
        let graph = try callGraph(try compile(["Leaves.swift": Self.leavesSource], folder: "input:/leaves/Demo"))
        XCTAssertTrue(Set(["Dispatch", "Foundation", "Swift", "XCTest", "_Concurrency"]).isSubset(of: graph.sdkModules),
                      "\(graph.sdkModules)")

        let verdicts = TestCallWalk(graphs: [graph], list: try TestCallList(shipped: TestCallList.shipped, project: nil)).verdicts()

        let byClass = Dictionary(uniqueKeysWithValues: verdicts.classes.map { ($0.testClass, $0) })
        let expected: [(String, TestClassVerdicts.Verdict)] = [
            ("HeldTests", .pure), ("WallClockTests", .clock), ("ElapsedTests", .clock), ("DispatchElapsedTests", .clock),
            ("UptimeTests", .clock), ("TrustTests", .clock),
            ("HostTests", .ambient), ("ProcessIdentifierTests", .ambient), ("OtherProgramTests", .ambient),
            ("AddressTests", .ambient),
        ]
        for (name, verdict) in expected {
            let entry = try XCTUnwrap(byClass["Demo.\(name)"], "\(byClass.keys.sorted())")
            XCTAssertEqual(entry.verdict, verdict, "\(name): \(entry.path)")
        }
        XCTAssertEqual(verdicts.unclassified, [], "every external is the SDK's")
    }

    /// A module is the SDK's when its framework or Swift module is in the SDK or the
    /// toolchain; a package's is not.
    func test_theSDKsModulesAreFoundInTheSDKAndTheToolchain() throws {
        let swiftc = try XCTUnwrap(SwiftToolDiscovery.locate("swiftc"))
        let folders = SwiftCompiler.providedModuleFolders(sdkPath: resolveSDKPath(), compilerPath: swiftc)
        for module in ["Foundation", "Swift", "_Concurrency", "Dispatch", "Darwin", "os", "CryptoKit", "Security", "XCTest",
                       "AVFoundation", "CoreFoundation"] {
            XCTAssertTrue(SwiftCompiler.isProvided(module: module, in: folders), module)
        }
        for module in ["GRDB", "Demo", "Models"] {
            XCTAssertFalse(SwiftCompiler.isProvided(module: module, in: folders), module)
        }
    }

    // MARK: - What the graph says

    private static let dateInit       = "s:10Foundation4DateVACycfc"
    private static let clockNow       = "s:4Demo5ClockP3now10Foundation4DateVyF"
    private static let systemClockNow = "s:4Demo11SystemClockV3now10Foundation4DateVyF"

    func test_aWitnessOfARequirementOverridesItAndItsCallIsAnExternal() throws {
        let graph = try callGraph(try compile(Self.sources, folder: "input:/one/Demo"))

        XCTAssertEqual(graph.module, "Demo")
        let now = try definition(graph, named: "SystemClock.now()")
        XCTAssertEqual(now.symbol.usr, Self.systemClockNow)
        XCTAssertEqual(now.symbol.module, "Demo")
        XCTAssertEqual(now.container, "s:4Demo11SystemClockV")
        XCTAssertEqual(now.overrides, [Self.clockNow])
        XCTAssertTrue(now.calls.contains(Self.dateInit), "\(now.calls)")
        XCTAssertTrue(graph.externals.contains(.init(usr: Self.dateInit, module: "Foundation", qualifiedName: "Date.init()")),
                      "\(graph.externals)")
    }

    /// The closure's call to the clock and the private function's call are `label()`'s, and
    /// so is the read of the stored property the closure captures.
    func test_aClosuresCallsAreItsFunctions() throws {
        let graph = try callGraph(try compile(Self.sources, folder: "input:/one/Demo"))

        let label = try definition(graph, named: "Stamp.label()")
        let shuffled = try definition(graph, named: "shuffled(_:)")
        XCTAssertEqual(label.container, "s:4Demo5StampC")
        XCTAssertTrue(label.calls.contains(Self.clockNow), "\(label.calls)")
        XCTAssertTrue(label.calls.contains(shuffled.symbol.usr), "\(label.calls)")
        XCTAssertTrue(label.calls.contains("s:4Demo5StampC5clockAA5Clock_pvp"), "\(label.calls)")
        XCTAssertNil(shuffled.container)
        let shuffledCalls = graph.externals.filter { shuffled.calls.contains($0.usr) }.map(\.qualifiedName)
        XCTAssertTrue(shuffledCalls.contains("Sequence.shuffled()"), "\(shuffledCalls)")
    }

    /// A stored property's initializer is a definition of its own, which the type's
    /// initializer runs.
    func test_aPropertyInitializerIsADefinitionTheInitializerCalls() throws {
        let graph = try callGraph(try compile(Self.sources, folder: "input:/one/Demo"))

        let made = try definition(graph, named: "Stamp.made")
        XCTAssertEqual(made.container, "s:4Demo5StampC")
        XCTAssertEqual(made.calls, [Self.dateInit])
        XCTAssertTrue(try definition(graph, named: "Stamp.init(clock:)").calls.contains(made.symbol.usr))
    }

    func test_aTestClassNamesXCTestCaseAmongItsBases() throws {
        let graph = try callGraph(try compile(Self.sources, folder: "input:/one/Demo"))

        let types = Dictionary(uniqueKeysWithValues: graph.types.map { ($0.symbol.qualifiedName, $0) })
        XCTAssertEqual(types["StampTests"]?.bases, ["c:objc(cs)XCTestCase"])
        XCTAssertEqual(types["SystemClock"]?.bases, ["s:4Demo5ClockP"])
        XCTAssertEqual(types["Clock"]?.bases, [])
        let test = try definition(graph, named: "StampTests.testLabel()")
        XCTAssertEqual(test.container, types["StampTests"]?.symbol.usr)
        XCTAssertTrue(test.calls.contains(try definition(graph, named: "Stamp.label()").symbol.usr), "\(test.calls)")
    }

    /// The same sources in two folders — two sandboxes, two paths on every source — publish
    /// one value: nothing of where they were compiled reaches it.
    func test_theSameSourcesInTwoFoldersPublishOneValue() throws {
        let first  = try XCTUnwrap(try compile(Self.sources, folder: "input:/one/Demo").outputValues[SwiftCompiler.outputCallGraph])
        let second = try XCTUnwrap(try compile(Self.sources, folder: "input:/elsewhere/deeper/Demo")
                                    .outputValues[SwiftCompiler.outputCallGraph])

        XCTAssertNil(first.errorDocument)
        XCTAssertEqual(try first.expectValue(), try second.expectValue())
        let text = try first.expectValue().resolveAsString()
        XCTAssertFalse(text.contains("input:"), "the graph names a source path")
        XCTAssertFalse(text.contains(NSTemporaryDirectory()), "the graph names the sandbox")
    }

    // MARK: - Debug information

    /// `debugInformation=true` puts DWARF in the object: the sources by their paths in the
    /// input file system, the sandbox as `/semel`, never its real folder, so the same
    /// compile gives the same bytes every run; without it, none.
    func test_debugInformationIsDWARFThatNamesNoSandbox() throws {
        func object(_ configuration: [String]) throws -> [UInt8] {
            try XCTUnwrap(try compile(Self.sources, folder: "input:/one/Demo", configuration: configuration)
                .outputValues[SwiftCompiler.outputObject]).expectValue().resolve()
        }
        let first = try object(["debugInformation=true"])
        let second = try object(["debugInformation=true"])
        let without = try object([])

        XCTAssertTrue(first == second, "two runs of one compile differ")
        let text = String(decoding: first, as: UTF8.self)
        XCTAssertTrue(text.contains("__debug_info"), "no DWARF")
        XCTAssertTrue(text.contains("input:/one/Demo/Clock.swift"), "the source is not named as the input file system names it")
        XCTAssertTrue(text.contains(ToolSandbox.canonicalRootName), "the compilation directory is not /semel")
        XCTAssertFalse(text.contains(NSTemporaryDirectory()), "the object names the sandbox")
        XCTAssertFalse(String(decoding: without, as: UTF8.self).contains("__debug_info"), "DWARF without asking")
    }

    // MARK: - Asked or not

    /// Not asked, the compile is as it was and the port holds the empty file.
    func test_notAskedTheCompileWritesNoIndexAndPublishesTheEmptyFile() throws {
        let output = try compile(Self.sources, folder: "input:/one/Demo", configuration: [])

        XCTAssertEqual(try XCTUnwrap(output.outputValues[SwiftCompiler.outputCallGraph]).expectValue(), try "".intern())
        XCTAssertNotEqual(try XCTUnwrap(output.outputValues[SwiftCompiler.outputObject]).expectValue(), try "".intern())
    }

    /// The library's bytes key a compile that reads a store with it, and no other.
    func test_theIndexStoreLibraryKeysOnlyACompileThatAsks() throws {
        let base = ["toolDescriptor.name": descriptor.name, "toolDescriptor.version": descriptor.version,
                    "toolDescriptor.platform": descriptor.platform, "toolDescriptor.architecture": descriptor.architecture]

        XCTAssertNil(SwiftCompiler.indexStoreCacheKeyMaterial(configuration: base))
        let asked = try XCTUnwrap(SwiftCompiler.indexStoreCacheKeyMaterial(configuration: base.merging(["callGraph": "true"]) { $1 }))
        XCTAssertTrue(asked.hasPrefix("indexStore="), asked)
    }
}

// MARK: - Without a compiler

/// What the node asks of swiftc, with a runner that runs nothing.
final class SwiftCompilerCallGraphArgumentTests: SemelSwiftTestCase {

    private let executor = RecordingToolRunner()

    override func setUpWithError() throws {
        try super.setUpWithError()
        ToolRunnerRegistry.instance.registerTool(descriptor: ToolDescriptor(name: "swiftc", version: "test-swiftc", platform: "macOS",
                                                                            architecture: "arm64", recursiveHash: nil),
                                                 toolExecutor: executor)
    }

    private func compile(configuration extraConfiguration: [String]) throws -> ProcessOutput {
        let folder = "input:/pkg/Demo"
        let configuration = (["toolDescriptor.name=swiftc", "toolDescriptor.version=test-swiftc", "toolDescriptor.platform=macOS",
                              "toolDescriptor.architecture=arm64", "moduleName=Demo", "explicitModules=false"]
                             + extraConfiguration).joined(separator: "\n")
        let entries = [FolderManifestEntry(name: "Demo.swift", isFolder: false, isPinned: true)]
        return try SwiftCompiler(thisNode: NodeRecord(id: 1, kind: SwiftCompiler.kind)).process(input: ProcessInput(inputValues: [
            SwiftCompiler.configuration:    ["config": .value(try configuration.intern())],
            SwiftCompiler.inputFolder:      ["folder0": .value(try FolderManifest(baseFolderPath: folder, entries: entries).toJSON().intern())],
            SwiftCompiler.inputFolderTrees: [folder: .value(try FolderSubtreeManifest.folding(at: folder, listings: [folder: entries])
                                                                .toJSON().intern())],
            SwiftCompiler.inputSourceFiles: ["\(folder)/Demo.swift": .value(try "let demo = 1".intern())],
            SwiftCompiler.bridgingHeader:   [:],
        ]))
    }

    /// Asked, a typecheck beside the compile writes the index, with the compile's language and
    /// search paths and sources, and the compile's own command line is the one it has without.
    func test_askedATypecheckBesideTheCompileWritesTheIndex() throws {
        _ = try compile(configuration: [])
        let plain = try XCTUnwrap(executor.invocations.last).arguments

        _ = try compile(configuration: ["callGraph=true"])

        let runs = executor.invocations.suffix(2)
        XCTAssertEqual(runs.count, 2)
        let compile = try XCTUnwrap(runs.first { !$0.arguments.contains("-typecheck") })
        let indexing = try XCTUnwrap(runs.first { $0.arguments.contains("-typecheck") })
        XCTAssertEqual(compile.arguments, plain)
        XCTAssertFalse(compile.expectedOutputFolders.contains(SwiftCompiler.indexStoreFolder))
        let flag = try XCTUnwrap(indexing.arguments.firstIndex(of: "-index-store-path"))
        XCTAssertEqual(indexing.arguments[flag + 1], SwiftCompiler.indexStoreFolder)
        XCTAssertTrue(indexing.arguments.contains("-index-ignore-system-modules"))
        XCTAssertEqual(indexing.expectedOutputFolders, [SwiftCompiler.indexStoreFolder])
        XCTAssertEqual(indexing.expectedOutputFileNames, [])
        for shared in ["-module-name", "Demo", "-parse-as-library", "input:/pkg/Demo/Demo.swift"] {
            XCTAssertTrue(indexing.arguments.contains(shared), "\(shared) missing from \(indexing.arguments)")
        }
        for compileOnly in ["-c", "-o", "-emit-module", "-file-compilation-dir"] {
            XCTAssertFalse(indexing.arguments.contains(compileOnly), "\(compileOnly) in \(indexing.arguments)")
        }
    }

    func test_notAskedNothingIndexes() throws {
        let output = try compile(configuration: [])

        XCTAssertEqual(executor.invocations.count, 1)
        let invocation = try XCTUnwrap(executor.invocations.last)
        XCTAssertFalse(invocation.arguments.contains { $0.hasPrefix("-index") || $0 == "-typecheck" }, "\(invocation.arguments)")
        XCTAssertEqual(try XCTUnwrap(output.outputValues[SwiftCompiler.outputCallGraph]).expectValue(), try "".intern())
    }

    /// A store the node cannot read is the graph's failure alone: the module stands.
    func test_aStoreThatCannotBeReadFailsTheGraphAndNotTheModule() throws {
        executor.producedFiles["Demo.swiftmodule"] = Array("module".utf8)

        let output = try compile(configuration: ["callGraph=true"])

        XCTAssertNotNil(try XCTUnwrap(output.outputValues[SwiftCompiler.outputCallGraph]).errorDocument)
        XCTAssertEqual(try XCTUnwrap(output.outputValues[SwiftCompiler.outputModule]).expectValue(), try "module".intern())
    }
}

// MARK: - Names

/// The names a person reads a symbol by, from USRs the index wrote on Swift 6.4.
final class SwiftSymbolNamesTests: SemelSwiftTestCase {

    private func symbol(_ usr: String, _ name: String, kind: IndexSymbolKind = .instanceMethod) -> SwiftCallGraph.Symbol {
        SwiftSymbolNames.symbol(IndexSymbol(usr: usr, name: name, kind: kind, subkind: 0))
    }

    func test_aSwiftSymbolIsNamedInItsTypesLessItsModule() {
        XCTAssertEqual(symbol("s:10Foundation4DateVACycfc", "init()"),
                       .init(usr: "s:10Foundation4DateVACycfc", module: "Foundation", qualifiedName: "Date.init()"))
        XCTAssertEqual(symbol("s:4Demo5StampC5labelSSvg", "getter:label"),
                       .init(usr: "s:4Demo5StampC5labelSSvg", module: "Demo", qualifiedName: "Stamp.label.getter"))
        XCTAssertEqual(symbol("s:s5print_9separator10terminatoryypd_S2StF", "print(_:separator:terminator:)").qualifiedName,
                       "print(_:separator:terminator:)")
    }

    /// A generic clause, an extension of the standard library, an operator and a private
    /// declaration's discriminator are each read past.
    func test_whatADemangledNameAddsIsLeftOut() {
        XCTAssertEqual(symbol("s:STsSL7ElementRpzrlE6sortedSayABGyF", "sorted()"),
                       .init(usr: "s:STsSL7ElementRpzrlE6sortedSayABGyF", module: "Swift", qualifiedName: "Sequence.sorted()"))
        XCTAssertEqual(symbol("s:s17FixedWidthIntegerPsE6random2inxSNyxG_tFZ", "random(in:)").qualifiedName,
                       "FixedWidthInteger.random(in:)")
        XCTAssertEqual(symbol("s:SLsE3zzzoiySNyxGx_xtFZ", "...(_:_:)").qualifiedName, "Comparable....(_:_:)")
        XCTAssertEqual(symbol("s:4User6secret33_2AEEBB158C82BEF9797A8B00944DE579LL10Foundation4UUIDVyF", "secret()"),
                       .init(usr: "s:4User6secret33_2AEEBB158C82BEF9797A8B00944DE579LL10Foundation4UUIDVyF",
                             module: "User", qualifiedName: "secret()"))
    }

    /// An Objective-C USR names its class, not its module; a Swift `NSObject` subclass's
    /// does both.
    func test_anObjectiveCMemberIsNamedInItsClass() {
        XCTAssertEqual(symbol("c:objc(cs)NSProcessInfo(cm)processInfo", "getter:processInfo"),
                       .init(usr: "c:objc(cs)NSProcessInfo(cm)processInfo", module: nil, qualifiedName: "NSProcessInfo.processInfo.getter"))
        XCTAssertEqual(symbol("c:@M@Demo@objc(cs)StampTests(im)testLabel", "testLabel()"),
                       .init(usr: "c:@M@Demo@objc(cs)StampTests(im)testLabel", module: "Demo", qualifiedName: "StampTests.testLabel()"))
        XCTAssertEqual(symbol("c:objc(cs)XCTestCase", "XCTestCase", kind: .classType).qualifiedName, "XCTestCase")
    }
}
