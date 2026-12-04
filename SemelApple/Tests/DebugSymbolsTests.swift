//
//  DebugSymbolsTests.swift
//  SemelAppleTests
//
//  A release build's dSYM and stripped executable (DebugSymbols.swift), with the machine's
//  dsymutil and strip over an executable linked here as the Swift linker links one: objects
//  under `objects/`, the debug map naming them by that relative path (`-oso_prefix .`).
//

@testable import SemelApple
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class DebugSymbolsTests: SemelAppleTestCase {

    private let dsymutil = ToolDescriptor(name: "dsymutil", version: "test", platform: "macOS", architecture: "arm64", recursiveHash: nil)
    private let strip = ToolDescriptor(name: "strip", version: "test", platform: "macOS", architecture: "arm64", recursiveHash: nil)
    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-debug-symbols-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("objects"), withIntermediateDirectories: true)
        ToolRunnerRegistry.instance.registerTool(descriptor: dsymutil,
                                                 toolExecutor: try LocalFileSystemTool(localPath: try XCTUnwrap(AppleToolDiscovery.locate("dsymutil"))))
        ToolRunnerRegistry.instance.registerTool(descriptor: strip,
                                                 toolExecutor: try LocalFileSystemTool(localPath: try XCTUnwrap(AppleToolDiscovery.locate("strip"))))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private static let source = """
        @inline(never) public func probeFunction(_ value: Int) -> Int { value * 3 + 1 }
        print(probeFunction(Int(CommandLine.arguments.count)))

        """

    /// `objects/probe.o` compiled with DWARF and linked into `Probe` from `folder`, as a
    /// link in a sandbox lays and names its objects.
    private func linked() throws -> (executable: Data, object: Data) {
        try Data(Self.source.utf8).write(to: folder.appendingPathComponent("main.swift"))
        try run(["swiftc", "-g", "-c", "main.swift", "-o", "objects/probe.o", "-file-compilation-dir", ToolSandbox.canonicalRootName])
        try run(["swiftc", "objects/probe.o", "-o", "Probe", "-Xlinker", "-oso_prefix", "-Xlinker", "."])
        return (try Data(contentsOf: folder.appendingPathComponent("Probe")),
                try Data(contentsOf: folder.appendingPathComponent("objects/probe.o")))
    }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    private func configuration(_ descriptor: ToolDescriptor, _ extra: [String] = []) throws -> NodeValue {
        .value(try (["toolDescriptor.name=\(descriptor.name)", "toolDescriptor.version=\(descriptor.version)",
                     "toolDescriptor.platform=\(descriptor.platform)", "toolDescriptor.architecture=\(descriptor.architecture)"]
                    + extra).joined(separator: "\n").intern())
    }

    private func dsym(executable: Data, object: Data) throws -> NodeValue? {
        let objects = TreeManifest(entries: [TreeManifestEntry(path: "probe.o", hash: try object.intern(), mode: FileMetadata.defaultMode)])
        let node = try DSYMGenerator(thisNode: NodeRecord(id: 1, kind: DSYMGenerator.kind))
        return try node.process(input: ProcessInput(inputValues: [
            DSYMGenerator.configuration: ["config": try configuration(dsymutil)],
            DSYMGenerator.executable:    ["Probe": .value(try executable.intern())],
            DSYMGenerator.input:         [:],
            DSYMGenerator.objectTrees:   ["Probe objects": .value(try objects.toJSON().intern())],
        ])).outputValues[DSYMGenerator.dsym]
    }

    /// The file `path` of a published tree, written out for the machine's tools to read.
    private func file(_ path: String, of tree: NodeValue?) throws -> URL {
        let manifest: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try XCTUnwrap(tree).expectValue().resolveAsString())
        let entry = try XCTUnwrap(manifest.entries.first { $0.path == path }, "\(manifest.entries.map(\.path))")
        guard case .file(let hash, _) = entry.content else {
            throw XCTSkip("not a file")
        }
        let url = folder.appendingPathComponent("read-\(UUID().uuidString)")
        try Data(try hash.resolve()).write(to: url)
        return url
    }

    private func uuid(of url: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["dwarfdump", "--uuid", url.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return try XCTUnwrap(output.split(separator: " ").dropFirst().first.map(String.init), output)
    }

    /// The dSYM holds the objects' DWARF, found through the debug map's relative paths, and
    /// two runs make the same bytes.
    func test_theDSYMHoldsTheDebugInformationTheObjectsHad() throws {
        let built = try linked()

        let first = try dsym(executable: built.executable, object: built.object)
        let second = try dsym(executable: built.executable, object: built.object)

        XCTAssertNil(first?.errorDocument, "\(String(describing: first?.errorDocument))")
        XCTAssertEqual(try first?.expectValue(), try second?.expectValue())
        let dwarf = try file("Contents/Resources/DWARF/Probe", of: first)
        let text = String(decoding: try Data(contentsOf: dwarf), as: UTF8.self)
        XCTAssertTrue(text.contains("probeFunction"), "no DWARF for the function")
        XCTAssertEqual(try uuid(of: dwarf), try uuid(of: folder.appendingPathComponent("Probe")))
    }

    /// Without the objects the debug map names, there is nothing to gather: a failure, not
    /// an empty dSYM.
    func test_aMissingObjectFailsTheDSYM() throws {
        let built = try linked()
        let node = try DSYMGenerator(thisNode: NodeRecord(id: 1, kind: DSYMGenerator.kind))

        let output = try node.process(input: ProcessInput(inputValues: [
            DSYMGenerator.configuration: ["config": try configuration(dsymutil)],
            DSYMGenerator.executable:    ["Probe": .value(try built.executable.intern())],
            DSYMGenerator.input:         [:],
            DSYMGenerator.objectTrees:   [:],
        ])).outputValues[DSYMGenerator.dsym]

        XCTAssertNotNil(output?.errorDocument)
    }

    /// The stripped executable is smaller, has no local symbols, and keeps the UUID the dSYM
    /// is matched by.
    func test_strippingKeepsTheUUIDAndDropsTheSymbols() throws {
        let built = try linked()
        let node = try SymbolStripper(thisNode: NodeRecord(id: 1, kind: SymbolStripper.kind))

        let output = try node.process(input: ProcessInput(inputValues: [
            SymbolStripper.configuration: ["config": try configuration(strip, ["style=all"])],
            SymbolStripper.executable:    ["Probe": .value(try built.executable.intern())],
        ])).outputValues[SymbolStripper.output]

        let stripped = Data(try XCTUnwrap(output).expectValue().resolve())
        XCTAssertLessThan(stripped.count, built.executable.count)
        XCTAssertFalse(String(decoding: stripped, as: UTF8.self).contains("probe.o"), "the debug map is still there")
        let url = folder.appendingPathComponent("Stripped")
        try stripped.write(to: url)
        XCTAssertEqual(try uuid(of: url), try uuid(of: folder.appendingPathComponent("Probe")))
    }

    /// A style Xcode does not have is refused, naming those it has.
    func test_anUnknownStripStyleIsAnError() {
        XCTAssertThrowsError(try SymbolStripperConfiguration(properties: ["toolDescriptor.name": "strip", "toolDescriptor.version": "1",
                                                                          "toolDescriptor.platform": "macOS",
                                                                          "toolDescriptor.architecture": "arm64", "style": "most"]))
    }

    // MARK: - The emitter

    /// Xcode's rules: a dSYM for `dwarf-with-dsym`; a strip only when the build installs.
    func test_theSettingsDecideTheDSYMAndTheStrip() {
        let archive = XcodeBuildSettings(values: ["DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "DEPLOYMENT_POSTPROCESSING": "YES",
                                                  "STRIP_INSTALLED_PRODUCT": "YES", "STRIP_STYLE": "all"])
        let build = XcodeBuildSettings(values: ["DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym", "STRIP_INSTALLED_PRODUCT": "YES"])
        let debug = XcodeBuildSettings(values: ["DEBUG_INFORMATION_FORMAT": "dwarf"])

        XCTAssertTrue(XcodeFormulaEmitter.debugSymbols(archive) == (true, true, "all"))
        XCTAssertTrue(XcodeFormulaEmitter.debugSymbols(build) == (true, false, "all"))
        XCTAssertTrue(XcodeFormulaEmitter.debugSymbols(debug) == (false, false, "all"))
    }
}
