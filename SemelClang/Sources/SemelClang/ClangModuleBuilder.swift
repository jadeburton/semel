// ClangModuleBuilder.swift
// SemelClang
//
// One clang module, built once under one command, for every source whose scan names that
// command (#276).

import Foundation
import SemelNodeKit
import SemelDatabaseModels

/// Builds one module's `.pcm` with the command its importer's scan gave, and publishes it
/// with the `.pcm` of every module below it.
///
/// Demanded by a `ClangPreprocessor` from its source's `ClangModuleScan`, never wired by a
/// formula: what a source imports is known only once it is scanned. Every property is a
/// field of the scan or of the importer's configuration, both keyed inputs of the
/// importer: `module` and `arguments`, the canonical `-cc1` command; the importer's clang
/// as `toolDescriptor.*`; `sdkPath` and `sdkFingerprint`. Properties rather than a
/// configuration wire because the importer's configuration carries per-target literals —
/// `moduleName`, `headerMapProduct` — and a builder wired to it would be one node per
/// target for every module, the SDK's included; as properties, two targets whose scans give
/// one command for a module demand one node. `sdkFingerprint` is the importer's machine
/// line, so a changed SDK makes a new builder rather than waking an old one.
///
/// It runs `clang <arguments>` in a sandbox holding the files the module reads, at the
/// paths the importer had them — the trees on `trees`, each a `ClangModuleFiles`, and the
/// single files on `files`, by path — and the `closure` of each dependency on `modules`,
/// by name. An SDK module's builder has no file wire at all: its identity is its command,
/// tool and SDK, the same for every importer in the build that gives it that command.
///
/// `closure` is `explicit-modules/<Name>.pcm` for this module and every module below it, so
/// an importer wires only its direct imports, where a consumer of ~400 modules would
/// otherwise hold a wire per module. Two different files at one name — one module in two
/// contexts under one importer — is an error naming both.
public struct ClangModuleBuilder: Node {
    public static let kind: UInt = 63

    // MARK: Properties

    static let moduleProperty         = "module"
    static let argumentsProperty      = "arguments"
    static let sdkPathProperty        = sdkPathSettingKey
    static let sdkFingerprintProperty = sdkFingerprintMachineSettingKey

    // MARK: Ports

    /// Trees of the files the module reads (`ClangModuleFiles`), each entry at its path.
    static let trees = "trees"
    /// Single files the module reads, each at its wire's key.
    static let files = "files"
    /// The `closure` of each module this one imports, by the module's name.
    static let modules = "modules"
    /// The `.pcm`.
    static let module = "module"
    /// The `.pcm` and every one below it, at `explicit-modules/<Name>.pcm`.
    static let closure = "closure"
    static let errorLog = "errorLog"
    static let infoLog = "infoLog"

    public static let descriptor = NodeDescriptor(
        inputPorts: [.optional(trees, .many), .optional(files, .many), .optional(modules, .many)],
        outputPorts: [module, closure, errorLog, infoLog]
    )

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    /// clang's fingerprint and the SDK's, from the properties, as `clangToolCacheKeyMaterial`
    /// takes them from a configuration wire.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        let lines = [sdkCacheKeyMaterial(sdkPathIn: thisNode.properties),
                     toolBinaryCacheKeyMaterial(configuration: thisNode.properties)].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// A build's failure belongs to the module it builds.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        thisNode.properties[Self.moduleProperty].map { .target(name: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let properties = thisNode.properties
        let name = properties[Self.moduleProperty] ?? ""
        guard let arguments = try? [String].fromJSON(properties[Self.argumentsProperty] ?? ""), !arguments.isEmpty else {
            throw ClangModuleError.argumentsUnreadable(module: name)
        }
        var required = RequiredSettings(properties: properties, namespace: ClangPreprocessorConfiguration.settingNamespace)
        let toolDescriptor = ToolDescriptor(required: &required, properties: properties)
        try required.check()

        var inputFiles: [String: FileNameAndContent] = [:]
        for (_, value) in (input.inputValues[Self.trees] ?? [:]).sorted(by: { $0.key < $1.key }) {
            let tree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
            for entry in tree.entries where inputFiles[entry.path] == nil {
                inputFiles[entry.path] = entry.asInputFile
            }
        }
        for (path, value) in (input.inputValues[Self.files] ?? [:]).sorted(by: { $0.key < $1.key }) where inputFiles[path] == nil {
            inputFiles[path] = FileNameAndContent(filePath: path, hash: try value.expectValue())
        }
        var below = TreeMerge()
        for (dependency, value) in (input.inputValues[Self.modules] ?? [:]).sorted(by: { $0.key < $1.key }) {
            let closure: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
            if let collision = below.add(closure.entries, from: dependency) {
                throw collision
            }
        }
        let placed = inputFiles.keys.sorted().compactMap { inputFiles[$0] } + below.manifest.entries.map(\.asInputFile)

        let modulePath = ClangModuleScan.modulePath(of: name)
        let tool = try ToolRunnerRegistry.instance.tool(descriptor: toolDescriptor,
                                                        namespace:  ClangPreprocessorConfiguration.settingNamespace)
        let result = try tool.execute(arguments: arguments,
                                      environment: [:],
                                      inputFiles: placed,
                                      expectedOutputFileNames: [modulePath])

        let subject = ErrorDocument.Subject.target(name: name)
        var built = try result.asOutputNodeValue(tool: "clang", subject: subject)
        if case .value(let hash) = built, ToolSandbox.names(sandboxPath: result.resolvedSandboxPath, in: try hash.resolve()) {
            built = try ErrorDocument.engine(.toolOutputNamesItsSandbox(tool: "clang", file: modulePath), subject: subject).published()
        }
        let closure: NodeValue
        switch built {
        case .value(let hash):
            var merge = below
            if let collision = merge.add([TreeManifestEntry(path: modulePath, hash: hash, mode: FileMetadata.defaultMode)], from: name) {
                throw collision
            }
            closure = .value(try merge.manifest.toJSON().intern())
        case .noValue:
            closure = built
        }
        return .init(outputValues: [Self.module:   built,
                                    Self.closure:  closure,
                                    Self.errorLog: .value(try result.errorOutput.intern()),
                                    Self.infoLog:  .value(try result.infoOutput.intern())],
                     inputWireSpecs: [:])
    }
}

// MARK: - What an importer demands

/// Where each file a preprocess places comes from, so that a module reading it can be given
/// the same file by the same source: a header the walk or the include finder demanded is
/// that `StaticFile`; the source and the prefix header are the sources of this node's own
/// wires; a file of a tree is the tree's source, read through `ClangModuleFiles`. A file
/// the preprocessor makes itself — a link of the header map — has no source to name.
struct ClangModuleSources {
    enum Source: Equatable {
        case staticFile
        case ownWire(port: String, wire: String)
        case tree(port: String, wire: String, under: String)
    }

    private var byPath: [String: Source] = [:]
    /// The link entries of the trees, by path: a file read through one belongs to its tree.
    private var linksByPath: [String: Source] = [:]

    init(input: ProcessInput, sourcePath: String, headerPaths: [String]) throws {
        byPath[sourcePath] = .ownWire(port: ClangPreprocessor.sourceFileInput, wire: sourcePath)
        for path in headerPaths where byPath[path] == nil {
            byPath[path] = .staticFile
        }
        for wire in (input.inputValues[ClangPreprocessor.prefixHeader] ?? [:]).keys.sorted() where byPath[wire] == nil {
            byPath[wire] = .ownWire(port: ClangPreprocessor.prefixHeader, wire: wire)
        }
        // Each tree port in the order the preprocessor places them, a header tree under its
        // wire's key and a framework or module tree merged under its folder.
        let mergedUnder = [ClangPreprocessor.frameworkTrees: ClangPreprocessor.frameworksFolder,
                           ClangPreprocessor.moduleTrees:    ClangModuleTrees.folder]
        for port in [ClangPreprocessor.quoteHeaderTrees, ClangPreprocessor.headerTrees,
                     ClangPreprocessor.frameworkTrees, ClangPreprocessor.moduleTrees] {
            for (wire, value) in (input.inputValues[port] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let tree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
                let folder = mergedUnder[port] ?? wire
                let source = Source.tree(port: port, wire: wire, under: folder)
                for entry in tree.entries {
                    let path = entry.placed(under: Path(folder)).path
                    if byPath[path] == nil {
                        byPath[path] = source
                    }
                    if entry.symbolicLinkTarget != nil, linksByPath[path] == nil {
                        linksByPath[path] = source
                    }
                }
            }
        }
    }

    /// Where the file at `path` came from: its own, or the tree whose link it is read
    /// through; nil for a file nothing here names.
    func source(of path: String) -> Source? {
        if let source = byPath[path] {
            return source
        }
        let segments = Path(path).segments
        for count in stride(from: segments.count - 1, to: 0, by: -1) {
            if let source = linksByPath[segments.prefix(count).joined(separator: "/")] {
                return source
            }
        }
        return nil
    }
}

/// The builders a preprocess demands from its scan: one spec per module, each made once and
/// placed in every spec above it, so copies share their storage and fold as one row
/// (B-121).
///
/// Every property is a field of the scan or of the importer's configuration; every wire is
/// a `StaticFile` the importer demanded itself, or the source of one of its own wires by the
/// milestone-0 leaf. Nothing here reads how a leaf resolves — which node, how many share it
/// — and nothing a builder publishes depends on it.
struct ClangModuleBuilderSpecs {
    private let modulesByName: [String: ClangModuleScan.Module]
    private let sources: ClangModuleSources
    private let input: ProcessInput
    private let toolProperties: [String: String]
    private var made: [String: GraphSpecNode] = [:]
    /// The modules whose specs are being made, outermost first.
    private var making: [String] = []

    init(scan: ClangModuleScan, inputs: ClangPreprocessor.ClangPreprocessorInputs) throws {
        modulesByName = Dictionary(scan.modules.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        sources = try ClangModuleSources(input: inputs.processInput, sourcePath: inputs.inputSourceFile.filePath,
                                         headerPaths: inputs.headerFiles.map(\.filePath))
        input = inputs.processInput
        let configuration = inputs.configuration
        var properties = ["toolDescriptor.name":         configuration.toolDescriptor.name,
                          "toolDescriptor.version":      configuration.toolDescriptor.version,
                          "toolDescriptor.platform":     configuration.toolDescriptor.platform,
                          "toolDescriptor.architecture": configuration.toolDescriptor.architecture]
        properties[ClangModuleBuilder.sdkPathProperty] = configuration.sdkPath
        properties[ClangModuleBuilder.sdkFingerprintProperty] = configuration.sdkFingerprint
        toolProperties = properties
    }

    /// The builder of the module `name`, its dependencies' builders inside it. A scan whose
    /// modules import each other in a circle has no such spec, and fails naming the circle
    /// rather than recurse until the server's stack runs out.
    mutating func spec(of name: String) throws -> GraphSpecNode {
        if let spec = made[name] {
            return spec
        }
        if let start = making.firstIndex(of: name) {
            throw ClangModuleError.dependencyCycle(chain: Array(making[start...]) + [name])
        }
        guard let module = modulesByName[name] else {
            throw ClangModuleError.dependencyNotScanned(module: nil, dependency: name)
        }
        making.append(name)
        defer { making.removeLast() }
        var properties = toolProperties
        properties[ClangModuleBuilder.moduleProperty]    = module.name
        properties[ClangModuleBuilder.argumentsProperty] = try module.arguments.toJSON()

        // The module's own files and those of each module it imports: a header naming a
        // dependency by its path — `#import <FirebaseCore/FIRApp.h>` — is looked up on the
        // search paths before clang knows it for the module whose `.pcm` it loads, so the
        // file has to be there, though the scan records it as the dependency's alone.
        var paths = Set(module.inputFiles)
        for dependency in module.dependencies {
            paths.formUnion(modulesByName[dependency]?.inputFiles ?? [])
        }
        var files: [String: GraphSpecNode] = [:]
        var treePaths: [String: (port: String, wire: String, under: String, paths: [String])] = [:]
        for path in paths.sorted() {
            switch sources.source(of: path) {
            case nil:
                throw ClangModuleError.moduleReadsAFileWithoutASource(module: name, path: path)
            case .staticFile?:
                files[path] = .staticFile(at: path)
            case .ownWire(let port, let wire)?:
                files[path] = input.source(ofWire: wire, onPort: port)
            case .tree(let port, let wire, let under)?:
                treePaths["\(port) \(wire)", default: (port, wire, under, [])].paths.append(path)
            }
        }
        var trees: [String: GraphSpecNode] = [:]
        for key in treePaths.keys.sorted() {
            guard let group = treePaths[key] else {
                continue
            }
            trees[key] = try ClangModuleFiles.spec(under: group.under, paths: group.paths,
                                                   source: input.source(ofWire: group.wire, onPort: group.port))
        }
        var dependencies: [String: GraphSpecNode] = [:]
        for dependency in module.dependencies {
            dependencies[dependency] = try spec(of: dependency).port(ClangModuleBuilder.closure)
        }

        var inputs: [String: [String: GraphSpecNode]] = [:]
        if !trees.isEmpty {
            inputs[ClangModuleBuilder.trees] = trees
        }
        if !files.isEmpty {
            inputs[ClangModuleBuilder.files] = files
        }
        if !dependencies.isEmpty {
            inputs[ClangModuleBuilder.modules] = dependencies
        }
        let spec = GraphSpecNode(ClangModuleBuilder.self, properties: properties, inputs: inputs)
        made[name] = spec
        return spec
    }
}
