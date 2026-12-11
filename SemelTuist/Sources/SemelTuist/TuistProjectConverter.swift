//
//  TuistProjectConverter.swift
//  SemelTuist
//
//  Turns a Tuist project into formula text, the way `SwiftFormulaConverter` turns a
//  package manifest into one and `XcodeProjectConverter` an Xcode project: a formula names
//  the folder holding `Project.swift` —
//
//      include TuistProjectConverter(path: <.>, root: <.>, configuration: 'Debug', sdk: 'iphonesimulator').formula
//
//  — and the node wires what it needs itself, a pass at a time: first the manifest's
//  description, which `TuistManifestLoader` reads by running the manifest against
//  ProjectDescription, built for the Mac from the vendored sources the project holds
//  (`semel-swift prepare` copies them to `Dependencies/ProjectDescription`); then the trees
//  of the folders its globs start in. No Tuist binary runs. `TuistFormulaEmitter` writes
//  the formula; this node owns the wires and the waiting.

import Foundation
import SemelApple
import SemelDatabaseModels
import SemelNodeKit

public struct TuistProjectConverter: Node {
    public static let kind: UInt = 61

    /// 2: the formula is written by SemelApple's Apple target layer, as an Xcode project's
    /// is — Xcode's evaluation of the settings, its Swift settings, string catalogs, a
    /// signed Mac bundle — a static target's archive is no product (decision 5), and
    /// ProjectDescription is built under the host build's namespace, `host.swift`.
    public static let implementationVersion = 2

    // MARK: Ports

    /// The manifest's description, from `TuistManifestLoader`, one wire.
    static let description = "description"
    /// The trees of the folders the globs start in, by path.
    static let folders = "folders"
    static let formulaOutput = "formula"
    static let infoLog = "infoLog"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.dynamic(description), .dynamic(folders)],
        outputPorts: [formulaOutput, infoLog],
        inputPortsToleratingAbsentValue: [folders]
    )

    // MARK: - What a project reads

    /// The namespaces the formula and the nodes it asks for select from: the manifest's
    /// run and the build of the ProjectDescription it runs against, for the Mac; and what an
    /// Apple target's formula selects from for `sdk` (`AppleTargetEmitter`): the Swift
    /// compiler and linker, the catalog compilers, and for a signed platform the signer and
    /// what a signed build makes.
    public static func configNamespaces(forSDK sdk: String) -> [String] {
        [TuistManifestLoaderConfiguration.settingNamespace, HostBuild.swiftNamespace]
            + AppleTargetEmitter.configNamespaces(compilingCFamilySources: false, compilingInterfaceBuilderDocuments: false,
                                                  signingBundles: AppleTargetEmitter.signsBundles(forSDK: sdk),
                                                  generatingScanners: false, compilingDataModels: false)
    }

    /// The namespaces whose tool runs for the Mac whatever the project builds for: a
    /// project config never lays the platform's triple over them.
    public static let hostNamespaces: Set<String> = [TuistManifestLoaderConfiguration.settingNamespace, HostBuild.swiftNamespace]

    /// Where a project holds the vendored ProjectDescription sources, from its root, unless
    /// the formula names a folder (`projectDescription:`).
    public static let defaultDescriptionFolder = "Dependencies/ProjectDescription"

    // MARK: Properties

    var projectFolder: String {
        get throws {
            guard let path = thisNode.properties["path"] else {
                throw ErrorCondition.propertyMissing(type: "TuistProjectConverter", property: "path", alternatives: [])
            }
            return path
        }
    }

    var root: String {
        get throws { try thisNode.properties["root"] ?? projectFolder }
    }

    var configurationName: String { thisNode.properties["configuration"] ?? "Debug" }
    var sdk: String { thisNode.properties["sdk"] ?? "iphonesimulator" }

    var descriptionFolder: String {
        get throws { try thisNode.properties["projectDescription"] ?? "\(root)/\(Self.defaultDescriptionFolder)" }
    }

    // MARK: - The manifest's loader

    /// The settings `namespace` selects from the root's two files, with `literals` laid
    /// over them.
    static func configurationTree(namespace: String, root: String, literals: [String: String]) -> GraphSpecNode {
        let settings = GraphSpecNode.configMerger(base:     ["machine": .staticFile(at: "\(root)/semel.machine.config")],
                                                  override: ["project": .staticFile(at: "\(root)/semel.config")])
        return .literals(literals, over: .configFilter(prefix: namespace, input: ["config": settings]))
    }

    static func spec(_ typeName: String, inputs: [String: [String: GraphSpecNode]], port: String) -> GraphSpecNode {
        GraphSpecNode(typeName: typeName,
                      inputs: inputs.sorted { $0.key < $1.key }.map { input in
                          GraphSpecInputPort(portName: input.key,
                                             wires: input.value.sorted { $0.key < $1.key }.map { GraphSpecWire(name: $0.key, node: $0.value) })
                      },
                      outputPort: port)
    }

    /// The compile and the link of ProjectDescription for the Mac: the module the manifest
    /// imports and the library its run loads. Asked for by tree, as a converter asks for its
    /// reader, so every manifest of a root shares the one build.
    static func descriptionLibrarySpecs(sourceFolder: String, root: String) -> (module: GraphSpecNode, library: GraphSpecNode) {
        let compiler = spec("SwiftCompiler", inputs: [
            "configuration": ["config": configurationTree(namespace: HostBuild.swiftNamespace, root: root,
                                                          literals: ["moduleName": TuistManifestLoader.moduleName])],
            "inputFolder": ["folder0": .folderManifest(at: sourceFolder)],
        ], port: "swiftmodule")
        let objects = compiler.port("objects")
        let linker = spec("SwiftLinker", inputs: [
            "configuration": ["config": configurationTree(namespace: HostBuild.swiftNamespace, root: root,
                                                          literals: ["linkage": "dynamicLibrary",
                                                                     "outputName": TuistManifestLoader.libraryFileName])],
            "objectTrees": ["\(TuistManifestLoader.moduleName) objects": objects],
        ], port: "output")
        return (compiler, linker)
    }

    /// The loader of the manifest at `manifestPath`.
    static func loaderSpec(manifestPath: String, descriptionFolder: String, root: String) -> GraphSpecNode {
        let library = descriptionLibrarySpecs(sourceFolder: descriptionFolder, root: root)
        return GraphSpecNode(TuistManifestLoader.self, inputs: [
            TuistManifestLoader.configuration:      ["config": configurationTree(namespace: TuistManifestLoaderConfiguration.settingNamespace,
                                                                                 root: root, literals: [:])],
            TuistManifestLoader.manifest:           [manifestPath: .staticFile(at: manifestPath)],
            TuistManifestLoader.descriptionModule:  [TuistManifestLoader.moduleFileName: library.module],
            TuistManifestLoader.descriptionLibrary: [TuistManifestLoader.libraryFileName: library.library],
        ]).port(TuistManifestLoader.description)
    }

    // MARK: - Processing

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        thisNode.properties["path"].map { .project(path: "\($0)/Project.swift") }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let projectFolder = try projectFolder
        let root = try root
        let manifestPath = "\(projectFolder)/Project.swift"
        var specs: [String: [String: GraphSpecNode]] = [
            Self.description: [manifestPath: Self.loaderSpec(manifestPath: manifestPath, descriptionFolder: try descriptionFolder,
                                                             root: root)],
            Self.folders: [:],
        ]

        // ── the description, a pass later than the node's creation ──────────
        let project: TuistProjectDescription
        switch input.inputValues[Self.description]?[manifestPath] {
        case nil, .noValue(.pending), .noValue(.initializing):
            return Self.waiting(specs: specs)
        case .noValue:
            // The loader's own error document says what went wrong; this node's outputs
            // only follow it.
            return .init(outputValues: [Self.formulaOutput: .noValue(reason: .inputInError),
                                        Self.infoLog: .noValue(reason: .inputInError)],
                         inputWireSpecs: specs)
        case .value(let hash):
            project = try TuistProjectDescription.decode(json: try hash.resolveAsString())
        }

        let settings = project.resolvedSettings
        guard let configuration = settings.configurations.first(where: { $0.name == configurationName }) else {
            return failed(.settingNotAccepted(key: "configuration", value: configurationName,
                                              accepted: settings.configurations.map(\.name)), specs: specs)
        }
        let build = TuistFormulaEmitter.Build(root: root, projectFolder: projectFolder, configuration: configuration, sdk: sdk)

        // ── the trees of the folders the globs start in ─────────────────────
        let probe = TuistFormulaEmitter(project: project, build: build, listing: .init())
        var roots: [String] = []
        for target in project.targets where probe.isBuilt(target) {
            var patterns = target.sources.map { probe.relativePath($0.glob) }
            for resource in target.resources {
                switch resource {
                case .glob(let pattern, _):
                    patterns.append(probe.relativePath(pattern))
                case .folderReference:
                    continue
                }
            }
            for pattern in patterns {
                let glob = TuistGlob(pattern: pattern)
                // A path with no wildcard may be a file: the tree of its folder holds it.
                let folder = glob.hasWildcard ? glob.fixedPrefix : (glob.fixedPrefix as NSString).deletingLastPathComponent
                let path = probe.inputPath(folder)
                if !roots.contains(path) {
                    roots.append(path)
                }
            }
        }
        // A folder that holds another is walked once, as the outer one.
        let walked = roots.sorted().filter { candidate in
            !roots.contains { $0 != candidate && candidate.hasPrefix($0 + "/") }
        }
        for folder in walked {
            specs[Self.folders]?[folder] = .folderTree(at: folder)
        }
        let values = input.inputValues[Self.folders] ?? [:]
        guard walked.allSatisfy({ Self.hasSettled(values[$0]) }) else {
            return Self.waiting(specs: specs)
        }
        let trees = FolderTreeWalk.trees(in: input, port: Self.folders)
        var listing = TuistFormulaEmitter.Listing()
        for folder in walked {
            guard let tree = trees[folder] else {
                continue
            }
            for (path, manifest) in try tree.folderManifests(at: folder).sorted(by: { $0.key < $1.key }) {
                for entry in manifest.entries where entry.isPinned {
                    let relative = TuistFormulaEmitter.relative("\(path)/\(entry.name)", to: projectFolder)
                    if entry.isFolder {
                        listing.folders.append(relative)
                    } else {
                        listing.files.append(relative)
                    }
                }
            }
        }
        listing.files.sort()
        listing.folders.sort()

        // ── the formula ──────────────────────────────────────────────────────
        var emitter = TuistFormulaEmitter(project: project, build: build, listing: listing)
        let formula: String
        do {
            formula = try emitter.formula()
        } catch let failure as TuistFormulaEmitter.Failure {
            return failed(.manifestUnreadable(path: manifestPath, reason: failure.description), specs: specs)
        }
        let notices = project.unsupported.map { "\(project.name): \($0) is not built by Semel yet" } + emitter.notices
        if !notices.isEmpty {
            NodeNotice.post("Tuist project \(project.name): " + notices.joined(separator: "; "))
        }
        let log = (["converted \(project.name) for \(sdk), \(configurationName)"] + notices).joined(separator: "\n")
        return .init(outputValues: [Self.formulaOutput: .value(try formula.intern()),
                                    Self.infoLog: .value(try log.intern())],
                     inputWireSpecs: specs)
    }

    static func hasSettled(_ value: NodeValue?) -> Bool {
        switch value {
        case nil, .noValue(.pending), .noValue(.initializing):
            return false
        default:
            return true
        }
    }

    static func waiting(specs: [String: [String: GraphSpecNode]]) -> ProcessOutput {
        .init(outputValues: [formulaOutput: .noValue(reason: .pending), infoLog: .noValue(reason: .pending)],
              inputWireSpecs: specs)
    }

    private func failed(_ condition: ErrorCondition, specs: [String: [String: GraphSpecNode]]) -> ProcessOutput {
        let reason = (try? ErrorDocument.engine(condition, subject: errorSubject(input: nil)).asReason()) ?? .inputInError
        return .init(outputValues: [Self.formulaOutput: .noValue(reason: reason), Self.infoLog: .noValue(reason: reason)],
                     inputWireSpecs: specs)
    }
}
