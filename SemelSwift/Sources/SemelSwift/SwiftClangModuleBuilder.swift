// SwiftClangModuleBuilder.swift
// SemelSwift
//
// One clang module in the Swift importer's context, built once under one command, for every
// Swift compile whose scan names that command (#276, milestone 3).

import Foundation
import SemelNodeKit
import SemelDatabaseModels

/// Builds one clang module's `.pcm` for the Swift importer with the command its importer's
/// scan gave, `swift-frontend -emit-pcm`, and publishes it with the `.pcm` of every module
/// below it.
///
/// The Swift side's `ClangModuleBuilder`, run by swiftc rather than clang: the importer loads
/// only a `.pcm` its own clang built — the toolchain's clang inside swiftc, not the clang
/// binary beside it — under the importer's options. Demanded by a `SwiftCompiler` from its
/// `SwiftModuleScan`, never wired by a formula. Every property is a field of the scan or of
/// the importer's configuration, both keyed inputs of the importer: `module` and
/// `arguments`, the canonical command; the importer's swiftc as `toolDescriptor.*`; `sdk`
/// and `sdkFingerprint` from the configuration; `sdkPath` from the scan, whose commands name
/// it. Properties rather than a configuration wire, for the reason `ClangModuleBuilder`
/// gives: the configuration carries per-target literals, `moduleName` among them, and two
/// targets whose scans give one command for a module demand one node.
///
/// It runs `swiftc <arguments>` in a sandbox holding the files the module reads, at the
/// paths the importer had them — the trees on `trees`, each a `SwiftModuleFiles`, and the
/// single files on `files`, by path — and the `closure` of each dependency on `modules`, by
/// name. An SDK module's builder has no file wire at all.
public struct SwiftClangModuleBuilder: Node {
    public static let kind: UInt = 67

    // MARK: Properties

    static let moduleProperty         = "module"
    static let argumentsProperty      = "arguments"
    static let sdkProperty            = "sdk"
    static let sdkPathProperty        = sdkPathSettingKey
    static let sdkFingerprintProperty = sdkFingerprintMachineSettingKey

    // MARK: Ports

    /// Trees of the files the module reads (`SwiftModuleFiles`), each entry at its path.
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

    /// swiftc's fingerprint and the SDK's, from the properties: the SDK by the name the
    /// configuration knows it by and the path the scan named it at.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        let properties = thisNode.properties
        let sdk = properties[Self.sdkPathProperty].flatMap { path in
            sdkCacheKeyMaterial(sdkNamed: properties[Self.sdkProperty] ?? defaultSDKName, atPath: path)
        }
        let lines = [sdk, toolBinaryCacheKeyMaterial(configuration: properties)].compactMap { $0 }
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
            throw SwiftModuleError.argumentsUnreadable(module: name)
        }
        var required = RequiredSettings(properties: properties, namespace: SwiftCompilerConfiguration.settingNamespace)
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

        let modulePath = SwiftModuleScan.modulePath(of: name)
        let tool = try ToolRunnerRegistry.instance.tool(descriptor: toolDescriptor,
                                                        namespace:  SwiftCompilerConfiguration.settingNamespace)
        let result = try tool.execute(arguments: arguments,
                                      environment: [:],
                                      inputFiles: placed,
                                      expectedOutputFileNames: [modulePath])

        let subject = ErrorDocument.Subject.target(name: name)
        var built = try result.asOutputNodeValue(tool: "swiftc", subject: subject)
        if case .value(let hash) = built, ToolSandbox.names(sandboxPath: result.resolvedSandboxPath, in: try hash.resolve()) {
            built = try ErrorDocument.engine(.toolOutputNamesItsSandbox(tool: "swiftc", file: modulePath), subject: subject).published()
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

// MARK: - The files of a tree

/// The files of one tree a module build reads, placed where the importer placed them: the
/// Swift side's `ClangModuleFiles`, a node of this package because a toolchain package sees
/// no other's types; the subset is `TreeManifest.entries(reaching:under:)`, which both call.
///
/// `tree` is wired to the source of one of the compile's tree wires — its package products'
/// modules, its frameworks, its headers — by the milestone-0 leaf, and `under` is where the
/// compile laid that tree: `modules`, `frameworks`, `objc`, or the wire's own key for an
/// include tree. `paths` names the files the module reads, by their paths in the compile's
/// sandbox, as a JSON list. Without it a builder would be wired to a product's whole tree,
/// and an edit to one module of the product would rebuild every module of it. Not cached:
/// picking entries out of a manifest costs less than a lookup.
public struct SwiftModuleFiles: Node {
    public static let kind: UInt = 68

    /// Where the compile laid the tree, relative to its sandbox; empty for its root.
    static let underProperty = "under"
    /// The files wanted, by their paths in the compile's sandbox, as a JSON list.
    static let pathsProperty = "paths"

    static let tree  = "tree"
    static let files = "files"

    /// The one wire on `tree`, whatever the compile called its own.
    static let treeWire = "tree"

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(tree)],
        outputPorts: [files],
        cachesOutputs: false
    )

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    /// The demand for the files at `paths` of the tree the compile laid under `under`,
    /// which `source` stands for. Read at `files`.
    static func spec(under: String, paths: [String], source: GraphSpecNode) throws -> GraphSpecNode {
        GraphSpecNode(SwiftModuleFiles.self,
                      properties: [underProperty: under, pathsProperty: try paths.sorted().toJSON()],
                      inputs: [tree: [treeWire: source]]).port(files)
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let under = thisNode.properties[Self.underProperty] ?? ""
        let pathsText = thisNode.properties[Self.pathsProperty] ?? "[]"
        guard let paths = try? [String].fromJSON(pathsText) else {
            throw ErrorCondition.propertyNotOfForm(type: "SwiftModuleFiles", property: Self.pathsProperty, form: .jsonStringList)
        }
        let treeValue = try input.onlyWire(onRequiredPort: Self.tree).value
        let manifest: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try treeValue.expectValue().resolveAsString())
        let subset: [TreeManifestEntry]
        do {
            subset = try manifest.entries(reaching: paths, under: under)
        } catch let error as TreeManifest.SubsetError {
            throw SwiftModuleError(error)
        }
        return .init(outputValues: [Self.files: .value(try TreeManifest(entries: subset).toJSON().intern())],
                     inputWireSpecs: [:])
    }
}

// MARK: - What a compile demands

/// Where each file a compile places comes from, so that a module reading it can be given the
/// same file by the same source: a module map a walk found is the `StaticFile` the compile
/// demanded for it; the bridging header, an extra source, an imported `.swiftmodule` and a
/// macro are the sources of the compile's own wires; a file of a tree is the tree's source,
/// read through `SwiftModuleFiles`. A source the walk found is none of a clang module's.
struct SwiftModuleSources {
    enum Source: Equatable {
        case demanded(GraphSpecNode)
        case ownWire(port: String, wire: String)
        case tree(port: String, wire: String, under: String)
    }

    private var byPath: [String: Source] = [:]
    /// The link entries of the trees, by path: a file read through one belongs to its tree.
    private var linksByPath: [String: Source] = [:]

    init(input: ProcessInput, moduleMapFilesSpecs: [String: GraphSpecNode]) throws {
        for (path, spec) in moduleMapFilesSpecs.sorted(by: { $0.key < $1.key }) {
            byPath[path] = .demanded(spec)
        }
        // Each wire as the compile places it (`SwiftCompilerInputs`).
        let ownWires: [(port: String, path: (String) -> String)] = [
            (SwiftCompiler.bridgingHeader,        { (Path(SwiftCompiler.objectiveCFolder) / Path($0)).string }),
            (SwiftCompiler.inputExtraSourceFiles, { "extra/" + $0 }),
            (SwiftCompiler.inputModules,          { $0 + ".swiftmodule" }),
            (SwiftCompiler.macroExecutables,      { (Path(SwiftCompiler.macrosFolder) / Path($0)).string }),
        ]
        for own in ownWires {
            for wire in (input.inputValues[own.port] ?? [:]).keys.sorted() where byPath[own.path(wire)] == nil {
                byPath[own.path(wire)] = .ownWire(port: own.port, wire: wire)
            }
        }
        // Each tree port in the order the compile places them, a merged one under its
        // folder and an include tree under its wire's key.
        let mergedUnder = [SwiftCompiler.inputModuleTrees:    "modules",
                           SwiftCompiler.inputFrameworkTrees: SwiftCompiler.frameworksFolder,
                           SwiftCompiler.headerTrees:         SwiftCompiler.objectiveCFolder]
        for port in [SwiftCompiler.inputModuleTrees, SwiftCompiler.inputFrameworkTrees, SwiftCompiler.headerTrees,
                     SwiftCompiler.includeTrees] {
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

/// The builders a compile demands from its scan: one spec per module, each made once and
/// placed in every spec above it, so copies share their storage and fold as one row
/// (B-121).
///
/// Every property is a field of the scan or of the compile's configuration; every wire is a
/// `StaticFile` the compile demanded itself, or the source of one of its own wires by the
/// milestone-0 leaf. Nothing here reads how a leaf resolves — which node, how many share it
/// — and nothing a builder publishes depends on it.
struct SwiftClangModuleBuilderSpecs {
    private let modulesByName: [String: SwiftModuleScan.Module]
    private let sources: SwiftModuleSources
    private let input: ProcessInput
    private let toolProperties: [String: String]
    private var made: [String: GraphSpecNode] = [:]
    /// The modules whose specs are being made, outermost first.
    private var making: [String] = []

    init(scan: SwiftModuleScan, inputs: SwiftCompiler.SwiftCompilerInputs, moduleMapFilesSpecs: [String: GraphSpecNode]) throws {
        modulesByName = Dictionary(scan.modules.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        sources = try SwiftModuleSources(input: inputs.processInput, moduleMapFilesSpecs: moduleMapFilesSpecs)
        input = inputs.processInput
        let configuration = inputs.configuration
        var properties = ["toolDescriptor.name":         configuration.toolDescriptor.name,
                          "toolDescriptor.version":      configuration.toolDescriptor.version,
                          "toolDescriptor.platform":     configuration.toolDescriptor.platform,
                          "toolDescriptor.architecture": configuration.toolDescriptor.architecture]
        properties[SwiftClangModuleBuilder.sdkProperty]            = configuration.sdk
        properties[SwiftClangModuleBuilder.sdkPathProperty]        = scan.sdkPath
        properties[SwiftClangModuleBuilder.sdkFingerprintProperty] = configuration.sdkFingerprint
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
            throw SwiftModuleError.dependencyCycle(chain: Array(making[start...]) + [name])
        }
        guard let module = modulesByName[name] else {
            throw SwiftModuleError.dependencyNotScanned(module: nil, dependency: name)
        }
        making.append(name)
        defer { making.removeLast() }
        var properties = toolProperties
        properties[SwiftClangModuleBuilder.moduleProperty]    = module.name
        properties[SwiftClangModuleBuilder.argumentsProperty] = try module.arguments.toJSON()

        // The module's own files and those of each module it imports: a header naming a
        // dependency's header by its path is looked up on the search paths before clang
        // knows it for the module whose `.pcm` it loads, so the file has to be there.
        var paths = Set(module.inputFiles)
        for dependency in module.dependencies {
            paths.formUnion(modulesByName[dependency]?.inputFiles ?? [])
        }
        var files: [String: GraphSpecNode] = [:]
        var treePaths: [String: (port: String, wire: String, under: String, paths: [String])] = [:]
        for path in paths.sorted() {
            switch sources.source(of: path) {
            case nil:
                throw SwiftModuleError.moduleReadsAFileWithoutASource(module: name, path: path)
            case .demanded(let spec)?:
                files[path] = spec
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
            trees[key] = try SwiftModuleFiles.spec(under: group.under, paths: group.paths,
                                                   source: input.source(ofWire: group.wire, onPort: group.port))
        }
        var dependencies: [String: GraphSpecNode] = [:]
        for dependency in module.dependencies {
            dependencies[dependency] = try spec(of: dependency).port(SwiftClangModuleBuilder.closure)
        }

        var inputs: [String: [String: GraphSpecNode]] = [:]
        if !trees.isEmpty {
            inputs[SwiftClangModuleBuilder.trees] = trees
        }
        if !files.isEmpty {
            inputs[SwiftClangModuleBuilder.files] = files
        }
        if !dependencies.isEmpty {
            inputs[SwiftClangModuleBuilder.modules] = dependencies
        }
        let spec = GraphSpecNode(SwiftClangModuleBuilder.self, properties: properties, inputs: inputs)
        made[name] = spec
        return spec
    }
}
