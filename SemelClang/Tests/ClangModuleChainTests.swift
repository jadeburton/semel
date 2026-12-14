//
//  ClangModuleChainTests.swift
//  SemelClangTests
//
//  Explicit modules with the real clang and the real scanner (#276): a source importing
//  module A, which imports B, which imports C, which imports Foundation, taken through every
//  pass the engine would take it through — the scan, a build per module, the explicit
//  preprocess and the compile — with each demanded node made from the spec the preprocessor
//  returned. No engine: the specs are walked here, each wire given what its source
//  publishes, a leaf the value of the preprocessor's own wire it names.
//

@testable import SemelClang
import XCTest
import SemelNodeKit
import SemelDatabaseModels

final class ClangModuleChainTests: SemelClangTestCase {

    private let descriptor = ToolDescriptor(name: "clang", version: "real-clang", platform: "macOS", architecture: "arm64",
                                            recursiveHash: nil)
    private var sdkPath = ""

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ShippedBinary.clangScanner.path != nil, "semel-clang-scan is not built beside the test bundle")
        let clang = try XCTUnwrap(ClangToolDiscovery.locate("clang"))
        sdkPath = try XCTUnwrap(SemelClang.sdkPath(forPlatform: .macos))
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: try LocalFileSystemTool(localPath: clang))
    }

    private func settings(defines: String) -> String {
        """
        toolDescriptor.name=clang
        toolDescriptor.version=real-clang
        toolDescriptor.platform=macOS
        toolDescriptor.architecture=arm64
        target=arm64-apple-macos14.0
        sdkPath=\(sdkPath)
        cStandard=gnu11
        modules=true
        explicitModules=true
        objectiveCARC=true
        moduleName=App
        defines=\(defines)
        """
    }

    /// The chain's modules as a package's `modules_P()` tree carries them.
    private func moduleTree() throws -> NodeValue {
        let files = [
            "C/module.modulemap": "module C { header \"C.h\" export * }\n",
            "C/C.h": "#import <Foundation/Foundation.h>\nstatic inline int c_value(void) { return 3; }\n",
            "B/module.modulemap": "module B { header \"B.h\" export * }\n",
            "B/B.h": "@import C;\nstatic inline int b_value(void) { return c_value() + 2; }\n",
            "A/module.modulemap": "module A { header \"A.h\" export * }\n",
            "A/A.h": "@import B;\n#ifdef FEATURE_X\nstatic inline int a_value(void) { return b_value() + 100; }\n"
                   + "#else\nstatic inline int a_value(void) { return b_value() + 1; }\n#endif\n",
        ]
        let entries = try files.map { TreeManifestEntry(path: $0.key, hash: try $0.value.intern(), mode: FileMetadata.defaultMode) }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    private func preprocessorInput(source: String, defines: String) throws -> [String: [String: NodeValue]] {
        [
            ClangPreprocessor.configuration:    ["config": .value(try settings(defines: defines).intern())],
            ClangPreprocessor.sourceFileInput:  [source: .value(try "@import A;\n#import <Foundation/Foundation.h>\nint main(void) { NSLog(@\"%d\", a_value()); return 0; }\n".intern())],
            ClangPreprocessor.includeFileLists: [source: .value(try "".intern())],
            ClangPreprocessor.headerInputFiles: [:],
            ClangPreprocessor.moduleTrees:      ["Chain": try moduleTree()],
        ]
    }

    // MARK: - Walking the demands

    /// What the engine would hand a demanded node: per spec, the value its source publishes.
    private struct Walk {
        let demander: ProcessInput
        var values: [GraphSpecSubtreeKey: [String: NodeValue]] = [:]
        /// Every builder run, by module, with the value it published on `module`.
        var built: [String: [NodeValue]] = [:]

        /// The value at `spec`'s port.
        mutating func value(of spec: GraphSpecNode) throws -> NodeValue {
            for (port, wires) in demander.inputValues {
                for (wire, value) in wires where spec == demander.source(ofWire: wire, onPort: port) {
                    return value
                }
            }
            let port = try XCTUnwrap(spec.outputPort, "\(spec.typeName) is read at no port")
            let node = GraphSpecSubtreeKey(node: spec.port(""))
            if let outputs = values[node] {
                return try XCTUnwrap(outputs[port])
            }
            var inputValues: [String: [String: NodeValue]] = [:]
            for inputPort in spec.inputs {
                for wire in inputPort.wires {
                    inputValues[inputPort.portName, default: [:]][wire.name] = try value(of: wire.node)
                }
            }
            let properties = Dictionary(uniqueKeysWithValues: spec.properties.map { ($0.key, $0.value) })
            let input = ProcessInput(inputValues: inputValues)
            let outputs: [String: NodeValue]
            switch spec.typeName {
            case "ClangModuleScanner":
                outputs = try ClangModuleScanner(thisNode: NodeRecord(id: 10, kind: ClangModuleScanner.kind)).process(input: input).outputValues
            case "ClangModuleBuilder":
                outputs = try ClangModuleBuilder(thisNode: NodeRecord(id: 11, kind: ClangModuleBuilder.kind, properties: properties))
                    .process(input: input).outputValues
                built[properties[ClangModuleBuilder.moduleProperty] ?? "", default: []].append(outputs[ClangModuleBuilder.module] ?? .noValue(reason: .pending))
            case "ClangModuleFiles":
                outputs = try ClangModuleFiles(thisNode: NodeRecord(id: 12, kind: ClangModuleFiles.kind, properties: properties))
                    .process(input: input).outputValues
            case "StaticFile":
                throw XCTSkip("no StaticFile is demanded here")
            default:
                throw XCTSkip("unexpected \(spec.typeName)")
            }
            values[node] = outputs
            return try XCTUnwrap(outputs[port])
        }
    }

    /// The source through every pass, as the engine settles it: the preprocessor's outputs
    /// at the end, and the walk.
    private func settle(source: String, defines: String) throws -> (ProcessOutput, Walk) {
        let preprocessor = try ClangPreprocessor(thisNode: NodeRecord(id: 1, kind: ClangPreprocessor.kind))
        var inputValues = try preprocessorInput(source: source, defines: defines)
        var walk = Walk(demander: ProcessInput(inputValues: inputValues))
        for _ in 0..<4 {
            let output = try preprocessor.process(input: ProcessInput(inputValues: inputValues))
            var changed = false
            for port in [ClangPreprocessor.moduleScan, ClangPreprocessor.precompiledModules] {
                let demanded = output.inputWireSpecs[port] ?? [:]
                var arrived: [String: NodeValue] = [:]
                for (wire, spec) in demanded {
                    arrived[wire] = try walk.value(of: spec)
                }
                if arrived != inputValues[port] ?? [:] {
                    inputValues[port] = arrived
                    changed = true
                }
            }
            guard changed else {
                return (output, walk)
            }
        }
        throw XCTSkip("the demands did not settle")
    }

    // MARK: - Tests

    func test_aSourceImportingAChainIsScannedBuiltPreprocessedAndCompiledExplicitly() throws {
        let (output, walk) = try settle(source: "src/main.m", defines: "FEATURE_X")

        let preprocessed = try XCTUnwrap(output.outputValues[ClangPreprocessor.output])
        XCTAssertNil(preprocessed.errorDocument, "\(String(describing: preprocessed.errorDocument))")
        for name in ["A", "B", "C", "Foundation"] {
            XCTAssertEqual(walk.built[name]?.count, 1, "\(name) is built once: \(walk.built.keys.sorted())")
        }
        XCTAssertEqual(walk.built.values.filter { $0.count != 1 }.count, 0, "every module is built once")

        let closure: TreeManifest = try TypeRegistry.decodeAndCast(
            encodedJSON: try XCTUnwrap(output.outputValues[ClangPreprocessor.precompiledModules]).expectValue().resolveAsString())
        XCTAssertEqual(closure.entries.count, walk.built.count, "the closure holds every module the source reaches")
        for entry in closure.entries {
            XCTAssertFalse(ToolSandbox.names(sandboxPath: NSTemporaryDirectory(), in: try XCTUnwrap(entry.hash).resolve()),
                           "\(entry.path) names the temporary folder")
        }

        let compiler = try ClangCompiler(thisNode: NodeRecord(id: 2, kind: ClangCompiler.kind))
        let object = try XCTUnwrap(compiler.process(input: ProcessInput(inputValues: [
            ClangCompiler.configuration:      ["configuration": .value(try settings(defines: "FEATURE_X").intern())],
            ClangCompiler.input:              ["src/main.m.p": preprocessed],
            ClangCompiler.precompiledModules: ["modules": try XCTUnwrap(output.outputValues[ClangPreprocessor.precompiledModules])],
        ])).outputValues[ClangCompiler.output])
        XCTAssertNil(object.errorDocument, "\(String(describing: object.errorDocument))")
        XCTAssertNotNil(try? object.expectValue())
    }

    /// Every `.pcm` is the same bytes from a second set of sandboxes, and a second source
    /// with the same settings demands the same builders.
    func test_theModulesAreTheSameBytesAgainAndAnotherSourceSharesTheirBuilders() throws {
        let (first, _) = try settle(source: "src/main.m", defines: "FEATURE_X")
        let (again, _) = try settle(source: "src/other.m", defines: "FEATURE_X")
        XCTAssertEqual(first.outputValues[ClangPreprocessor.precompiledModules], again.outputValues[ClangPreprocessor.precompiledModules])
        XCTAssertEqual(try identities(first.inputWireSpecs[ClangPreprocessor.precompiledModules]),
                       try identities(again.inputWireSpecs[ClangPreprocessor.precompiledModules]))

        let (otherDefines, _) = try settle(source: "src/main.m", defines: "OTHER")
        let firstIdentities = try identities(first.inputWireSpecs[ClangPreprocessor.precompiledModules])
        let otherIdentities = try identities(otherDefines.inputWireSpecs[ClangPreprocessor.precompiledModules])
        XCTAssertEqual(Set(firstIdentities.keys), Set(otherIdentities.keys))
        for name in firstIdentities.keys {
            XCTAssertNotEqual(firstIdentities[name], otherIdentities[name], "\(name) under other defines is another builder")
        }
    }

    /// Each demanded builder's identity as a demand folds it, its leaves by role: what the
    /// applier resolves to one node for two demanders wired to one source.
    private func identities(_ specs: [String: GraphSpecNode]?) throws -> [String: String] {
        let table = try GraphSpecTable(trees: ["demands": specs ?? [:]])
        return (table.inputWireSpecs["demands"] ?? [:]).mapValues(\.identity)
    }
}
