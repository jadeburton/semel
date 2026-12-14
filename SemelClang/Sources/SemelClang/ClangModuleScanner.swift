// ClangModuleScanner.swift
// SemelClang
//
// clang's dependency scanner over the command a source's preprocess runs: which modules the
// source reaches, and the command that builds each (#276).

import Foundation
import SemelNodeKit
import SemelDatabaseModels

/// Scans one source for the clang modules it imports, as the preprocessor would load them,
/// and publishes what it found as a `ClangModuleScan`.
///
/// Demanded by a `ClangPreprocessor` with `explicitModules` once its headers are all in,
/// with that preprocessor's own inputs: each static wire by its source
/// (`ProcessInput.source(ofWire:onPort:)`), on a port of the same name here, and each header
/// the walk or the include finder found as the `StaticFile` the preprocessor demanded. So
/// the sandbox here is the preprocessor's, file for file, and the command is the one it runs
/// with its modules implicit, built by the same function (`ClangPreprocessor.command`), its
/// module cache inside the sandbox like the preprocessor's. One scanner per source; two
/// preprocessors of one source with one wiring share it.
///
/// The scanner is the one Xcode's explicit build calls, in the toolchain's `libclang.dylib`:
/// Xcode ships no `clang-scan-deps`. It runs in `semel-clang-scan`, shipped with Semel
/// (`ShippedBinary.clangScanner`), which loads the libclang beside the configured clang,
/// scans in this node's sandbox like any tool and writes what it found with every path
/// below the sandbox relative. This node puts that in canonical form
/// (`ClangModuleScan.init(raw:machineRoots:)`) and fails, naming it, on an absolute path
/// that is neither the SDK's nor the toolchain's.
public struct ClangModuleScanner: Node {
    public static let kind: UInt = 62

    // MARK: Ports

    /// The preprocessor's own static ports, by the same names.
    static let configuration     = ClangPreprocessor.configuration
    static let sourceFileInput   = ClangPreprocessor.sourceFileInput
    static let headerFolders     = ClangPreprocessor.headerFolders
    static let prefixHeader      = ClangPreprocessor.prefixHeader
    static let quoteHeaderTrees  = ClangPreprocessor.quoteHeaderTrees
    static let headerTrees       = ClangPreprocessor.headerTrees
    static let frameworkTrees    = ClangPreprocessor.frameworkTrees
    static let moduleTrees       = ClangPreprocessor.moduleTrees
    /// Each header the preprocessor was given, by its path: static here, since the
    /// preprocessor demands this node with its headers already known.
    static let headerInputFiles  = ClangPreprocessor.headerInputFiles

    static let scan     = "scan"
    static let errorLog = "errorLog"
    static let infoLog  = "infoLog"

    /// Where the scanner writes what it found, in the sandbox: a name no input takes.
    static let scanFileName = "module-scan.json"

    public static let descriptor = NodeDescriptor(
        inputPorts: [
            .required(configuration),
            .required(sourceFileInput),
            .optional(headerFolders, .many),
            .optional(prefixHeader),
            .optional(quoteHeaderTrees, .many),
            .optional(headerTrees, .many),
            .optional(frameworkTrees, .many),
            .optional(moduleTrees, .many),
            .optional(headerInputFiles, .many),
        ],
        outputPorts: [scan, errorLog, infoLog],
        // A header nobody pushed is left out, as the preprocessor leaves it out (B-79).
        inputPortsToleratingAbsentValue: [headerInputFiles]
    )

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    // MARK: The demand

    /// What a preprocessor demands to have its source scanned: this node wired as the
    /// preprocessor is, each static wire by its source, and `headerFiles`, the headers the
    /// preprocessor demanded, by path. Read at `scan`.
    static func spec(demandedBy input: ProcessInput, headerFiles: [String: GraphSpecNode]) -> GraphSpecNode {
        var inputs: [String: [String: GraphSpecNode]] = [:]
        for port in ClangPreprocessor.portsAScanReads {
            let wires = (input.inputValues[port] ?? [:]).keys.sorted()
            guard !wires.isEmpty else {
                continue
            }
            var sources: [String: GraphSpecNode] = [:]
            for wire in wires {
                sources[wire] = input.source(ofWire: wire, onPort: port)
            }
            inputs[port] = sources
        }
        if !headerFiles.isEmpty {
            inputs[headerInputFiles] = headerFiles
        }
        return GraphSpecNode(ClangModuleScanner.self, inputs: inputs).port(scan)
    }

    // MARK: Processing

    /// A scan's failure belongs to the source it scans.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.sourceFileInput]?.keys.min().map { .source(path: $0) }
    }

    /// `libclang=<fingerprint>` for the clang a configuration names; nil when this machine
    /// has no such clang, which fails the scan when it runs.
    static func libclangCacheKeyMaterial(configuration properties: [String: String]) -> String? {
        guard let clangPath = clangPath(configuration: properties),
              let fingerprint = toolBinaryFingerprint(ofFileAt: libclangPath(besideClangAt: clangPath)) else {
            return nil
        }
        return "libclang=\(fingerprint)"
    }

    /// `machineRoots=<folders>`: where a scan's absolute paths may be, as
    /// `ClangModuleScan.machineRoots` finds them on this machine for the clang and the SDK a
    /// configuration names. The scan keeps those paths — `-resource-dir` in the toolchain, a
    /// framework's map by whichever of the SDK's names clang met it by — so what it publishes
    /// depends on where the toolchain is and on the names the SDK's folder has beside it,
    /// neither of which the fingerprints say: they are in the key by their paths, and an
    /// Xcode moved, or another machine's, never hands back a scan naming folders it lacks.
    /// Nil when this machine has no such clang, which fails the scan when it runs.
    static func machineRootsCacheKeyMaterial(configuration properties: [String: String]) -> String? {
        guard let clangPath = clangPath(configuration: properties) else {
            return nil
        }
        let roots = ClangModuleScan.machineRoots(sdkPath: properties[sdkPathSettingKey], clangPath: clangPath)
        return "machineRoots=\(roots.joined(separator: ","))"
    }

    /// The path of the clang a configuration names, from the runner registered for it; nil
    /// when this machine has none, or it is no tool on disk.
    private static func clangPath(configuration properties: [String: String]) -> String? {
        guard let identity = ToolDescriptor.Identity(properties: properties),
              let descriptor = ToolRunnerRegistry.instance.registeredDescriptor(matching: identity),
              let tool = try? ToolRunnerRegistry.instance.tool(descriptor: descriptor,
                                                               namespace: ClangPreprocessorConfiguration.settingNamespace) else {
            return nil
        }
        return (tool as? LocalFileSystemTool)?.toolPath
    }

    /// The `libclang.dylib` of the toolchain the clang at `clangPath` belongs to:
    /// `<toolchain>/usr/lib/libclang.dylib` beside `<toolchain>/usr/bin/clang`.
    static func libclangPath(besideClangAt clangPath: String) -> String {
        URL(fileURLWithPath: clangPath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("lib").appendingPathComponent("libclang.dylib").path
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try ClangPreprocessorConfiguration(properties: [String: String](plainText: configurationText))
        let sourceWire = try input.onlyWire(onRequiredPort: Self.sourceFileInput)
        let sourceFile = FileNameAndContent(filePath: sourceWire.key, hash: try sourceWire.value.expectValue())
        var headerFiles: [FileNameAndContent] = []
        for (path, value) in (input.inputValues[Self.headerInputFiles] ?? [:]).sorted(by: { $0.key < $1.key }) {
            if case .noValue(reason: .initializing) = value {
                continue
            }
            headerFiles.append(.init(filePath: path, hash: try value.expectValue()))
        }
        let command = try ClangPreprocessor.command(
            configuration:     configuration,
            sourceFile:        sourceFile,
            headerFiles:       headerFiles,
            headerFolderPaths: FolderTreeWalk.manifests(in: input, port: Self.headerFolders).map(\.manifest.baseFolderPath),
            placed:            try ClangPreprocessor.PlacedHeaders(input: input, headerMapProduct: configuration.headerMapProduct),
            loading:           .scanned)

        let clang = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                         namespace:  ClangPreprocessorConfiguration.settingNamespace)
        guard let clangPath = (clang as? LocalFileSystemTool)?.toolPath else {
            throw ClangModuleError.clangPathUnknown
        }
        let scanner = try LocalFileSystemTool(localPath: try ShippedBinary.clangScanner.requirePath())
        let result = try scanner.execute(arguments: [Self.libclangPath(besideClangAt: clangPath), Self.scanFileName, clangPath]
                                                    + command.arguments,
                                         environment: configuration.environment,
                                         inputFiles: command.inputFiles,
                                         expectedOutputFileNames: [Self.scanFileName])

        var scan = try result.asOutputNodeValue(tool: "clang", subject: .source(path: sourceFile.filePath),
                                                settings: command.settings)
        if case .value(let hash) = scan {
            let raw: ClangModuleScan.Raw
            do {
                raw = try JSONDecoder().decode(ClangModuleScan.Raw.self, from: Data(try hash.resolve()))
            } catch {
                throw ClangModuleError.scanUnreadable(reason: "\(error)")
            }
            let canonical = try ClangModuleScan(raw: raw,
                                                machineRoots: ClangModuleScan.machineRoots(sdkPath: configuration.sdkPath,
                                                                                           clangPath: clangPath))
            scan = .value(try canonical.toJSON().intern())
        }
        return .init(outputValues: [Self.scan:     scan,
                                    Self.errorLog: .value(try result.errorOutput.intern()),
                                    Self.infoLog:  .value(try result.infoOutput.intern())],
                     inputWireSpecs: [:])
    }
}
