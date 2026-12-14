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
    /// 4: a C-family compile is wired to its preprocessor's `precompiledModules` (#276).
    public static let implementationVersion = 4

    // MARK: Ports

    /// What each manifest describes, from a `TuistManifestLoader` per manifest, by its path:
    /// `Tuist.swift`, the `Workspace.swift`, every `Project.swift` the graph reaches.
    static let description = "description"
    /// The trees of the folders the globs start in — a workspace's project globs, the
    /// targets' source and resource globs — by path.
    static let folders = "folders"
    /// The manifests of the root's folder, the project's and the root's `Tuist` folder:
    /// whether there is a workspace, a `Tuist.swift`, helpers.
    static let layout = "layout"
    static let formulaOutput = "formula"
    static let infoLog = "infoLog"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.dynamic(description), .dynamic(folders), .dynamic(layout)],
        outputPorts: [formulaOutput, infoLog],
        inputPortsToleratingAbsentValue: [folders, layout]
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

    /// The compile and the link of the project's `Tuist/ProjectDescriptionHelpers` for the
    /// Mac, as Tuist's `ProjectDescriptionHelpersBuilder` builds them: one module against
    /// ProjectDescription's, linked as a library against ProjectDescription's, which it finds
    /// beside itself — both are laid in the loader's one folder — and which every manifest
    /// but `Tuist.swift` loads.
    static func helpersLibrarySpecs(helpersFolder: String, description: (module: GraphSpecNode, library: GraphSpecNode),
                                    root: String) -> (module: GraphSpecNode, library: GraphSpecNode) {
        let compiler = spec("SwiftCompiler", inputs: [
            "configuration": ["config": configurationTree(namespace: HostBuild.swiftNamespace, root: root,
                                                          literals: ["moduleName": TuistManifestLoader.helpersModuleName])],
            "inputFolder": ["folder0": .folderManifest(at: helpersFolder)],
            "inputModules": [TuistManifestLoader.moduleName: description.module],
        ], port: "swiftmodule")
        let linker = spec("SwiftLinker", inputs: [
            "configuration": ["config": configurationTree(namespace: HostBuild.swiftNamespace, root: root,
                                                          literals: ["linkage": "dynamicLibrary",
                                                                     "outputName": TuistManifestLoader.helpersLibraryFileName,
                                                                     "arguments": "-Xlinker,-rpath,-Xlinker,@loader_path"])],
            "objectTrees": ["\(TuistManifestLoader.helpersModuleName) objects": compiler.port("objects")],
            "input": [TuistManifestLoader.libraryFileName: description.library],
        ], port: "output")
        return (compiler, linker)
    }

    /// The loader of the manifest at `manifestPath`, run against the helpers when
    /// `helpersFolder` names them.
    static func loaderSpec(manifestPath: String, descriptionFolder: String, helpersFolder: String?, root: String) -> GraphSpecNode {
        let library = descriptionLibrarySpecs(sourceFolder: descriptionFolder, root: root)
        var inputs: [String: [String: GraphSpecNode]] = [
            TuistManifestLoader.configuration:      ["config": configurationTree(namespace: TuistManifestLoaderConfiguration.settingNamespace,
                                                                                 root: root, literals: [:])],
            TuistManifestLoader.manifest:           [manifestPath: .staticFile(at: manifestPath)],
            TuistManifestLoader.descriptionModule:  [TuistManifestLoader.moduleFileName: library.module],
            TuistManifestLoader.descriptionLibrary: [TuistManifestLoader.libraryFileName: library.library],
        ]
        if let helpersFolder {
            let helpers = helpersLibrarySpecs(helpersFolder: helpersFolder, description: library, root: root)
            inputs[TuistManifestLoader.helpersModule] = [TuistManifestLoader.helpersModuleFileName: helpers.module]
            inputs[TuistManifestLoader.helpersLibrary] = [TuistManifestLoader.helpersLibraryFileName: helpers.library]
        }
        return GraphSpecNode(TuistManifestLoader.self, inputs: inputs).port(TuistManifestLoader.description)
    }

    // MARK: - Processing

    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        thisNode.properties["path"].map { .project(path: "\($0)/Project.swift") }
    }

    /// The wires a pass demands, by port.
    typealias Specs = [String: [String: GraphSpecNode]]

    /// The names a folder's manifest lists, or nil while it has not arrived; a folder that
    /// is not there lists nothing.
    static func entries(of value: NodeValue?) throws -> [FolderManifestEntry]? {
        switch value {
        case .value(let hash):
            let manifest: FolderManifest = try TypeRegistry.decodeAndCast(encodedJSON: try hash.resolveAsString())
            return manifest.entries.filter(\.isPinned)
        case nil, .noValue(.pending), .noValue(.initializing):
            return nil
        case .noValue:
            return []
        }
    }

    /// What a loader published: nothing yet, its own error, or a manifest's description.
    enum Loaded {
        case waiting
        case failed
        case manifest(TuistManifest)
    }

    static func loaded(_ value: NodeValue?) throws -> Loaded {
        switch value {
        case nil, .noValue(.pending), .noValue(.initializing):
            return .waiting
        case .noValue:
            return .failed
        case .value(let hash):
            return .manifest(try TuistManifest.decode(json: try hash.resolveAsString()))
        }
    }

    /// What the root's folders say before any manifest runs: whether the project folder
    /// holds a workspace, whether `Tuist.swift` configures the root, and the helpers'
    /// folder when the root has one. Nil while a folder's manifest has not arrived.
    func layout(input: ProcessInput, specs: inout Specs) throws -> (hasWorkspace: Bool, hasConfig: Bool, helpersFolder: String?)? {
        let projectFolder = try projectFolder
        let root = try root
        let values = input.inputValues[Self.layout] ?? [:]
        specs[Self.layout]?[root] = .folderManifest(at: root)
        specs[Self.layout]?[projectFolder] = .folderManifest(at: projectFolder)
        guard let rootEntries = try Self.entries(of: values[root]),
              let projectEntries = try Self.entries(of: values[projectFolder]) else {
            return nil
        }
        var helpersFolder: String?
        if rootEntries.contains(where: { $0.isFolder && $0.name == Self.tuistFolderName }) {
            let tuistFolder = "\(root)/\(Self.tuistFolderName)"
            specs[Self.layout]?[tuistFolder] = .folderManifest(at: tuistFolder)
            guard let tuistEntries = try Self.entries(of: values[tuistFolder]) else {
                return nil
            }
            if tuistEntries.contains(where: { $0.isFolder && $0.name == Self.helpersFolderName }) {
                helpersFolder = "\(tuistFolder)/\(Self.helpersFolderName)"
            }
        }
        return (projectEntries.contains { !$0.isFolder && $0.name == "Workspace.swift" },
                rootEntries.contains { !$0.isFolder && $0.name == "Tuist.swift" },
                helpersFolder)
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let projectFolder = try projectFolder
        let root = try root
        var specs: Specs = [Self.layout: [:], Self.description: [:], Self.folders: [:]]

        // ── the root's layout, a pass later than the node's creation ────────
        guard let layout = try layout(input: input, specs: &specs) else {
            return Self.waiting(specs: specs)
        }
        let descriptionFolder = try descriptionFolder
        func demandLoader(_ manifestPath: String, helpers: Bool) {
            specs[Self.description]?[manifestPath] = Self.loaderSpec(manifestPath: manifestPath, descriptionFolder: descriptionFolder,
                                                                     helpersFolder: helpers ? layout.helpersFolder : nil, root: root)
        }
        let descriptions = input.inputValues[Self.description] ?? [:]

        // ── Tuist.swift, and the workspace or the project ────────────────────
        var config = TuistConfigDescription.tuistDefault
        var waiting = false
        if layout.hasConfig {
            let configPath = "\(root)/Tuist.swift"
            demandLoader(configPath, helpers: false)
            switch try Self.loaded(descriptions[configPath]) {
            case .waiting:
                waiting = true
            case .failed:
                return Self.inError(specs: specs)
            case .manifest(.config(let read)):
                config = read
            case .manifest:
                return failed(.manifestUnreadable(path: configPath, reason: "it describes no Tuist configuration"), specs: specs)
            }
        }
        var projectFolders = [projectFolder]
        if layout.hasWorkspace {
            let workspacePath = "\(projectFolder)/Workspace.swift"
            demandLoader(workspacePath, helpers: true)
            switch try Self.loaded(descriptions[workspacePath]) {
            case .waiting:
                return Self.waiting(specs: specs)
            case .failed:
                return Self.inError(specs: specs)
            case .manifest(.workspace(let workspace)):
                guard let found = try workspaceProjects(workspace, input: input, specs: &specs) else {
                    return Self.waiting(specs: specs)
                }
                projectFolders = found
            case .manifest:
                return failed(.manifestUnreadable(path: workspacePath, reason: "it describes no workspace"), specs: specs)
            }
        }

        // ── every project, and every project one of them names ───────────────
        var projects: [String: TuistProjectDescription] = [:]
        var pending = projectFolders
        while !pending.isEmpty {
            let folder = pending.removeFirst()
            guard projects[folder] == nil else {
                continue
            }
            let manifestPath = "\(folder)/Project.swift"
            demandLoader(manifestPath, helpers: true)
            switch try Self.loaded(descriptions[manifestPath]) {
            case .waiting:
                waiting = true
            case .failed:
                return Self.inError(specs: specs)
            case .manifest(.project(let project)):
                projects[folder] = project
                for target in project.targets {
                    for case .project(_, let path) in target.dependencies {
                        let referenced = TuistGraphEmitter.folder(of: path, from: folder, root: root)
                        if projects[referenced] == nil && !pending.contains(referenced) {
                            pending.append(referenced)
                        }
                    }
                }
            case .manifest:
                return failed(.manifestUnreadable(path: manifestPath, reason: "it describes no project"), specs: specs)
            }
        }
        guard !waiting else {
            return Self.waiting(specs: specs)
        }

        // ── the trees of the folders the globs start in ─────────────────────
        let configurationName = thisNode.properties["configuration"] ?? config.defaultConfiguration ?? "Debug"
        var graph = TuistGraphEmitter(root: root, sdk: sdk, configurationName: configurationName, swiftVersion: config.defaultSwiftVersion)
        let folders = projects.keys.sorted()
        var roots: [String] = []
        for folder in folders {
            guard let project = projects[folder] else {
                continue
            }
            for path in graph.globRoots(of: project, folder: folder) where !roots.contains(path) {
                roots.append(path)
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
        var everything = TuistFormulaEmitter.Listing()
        for folder in walked {
            guard let tree = trees[folder] else {
                continue
            }
            for (path, manifest) in try tree.folderManifests(at: folder).sorted(by: { $0.key < $1.key }) {
                for entry in manifest.entries where entry.isPinned {
                    if entry.isFolder {
                        everything.folders.append("\(path)/\(entry.name)")
                    } else {
                        everything.files.append("\(path)/\(entry.name)")
                    }
                }
            }
        }
        graph.projects = folders.compactMap { folder in
            projects[folder].map { TuistGraphEmitter.Project(folder: folder, description: $0, listing: everything.relative(to: folder)) }
        }

        // ── the formula ──────────────────────────────────────────────────────
        let formula: String
        do {
            formula = try graph.formula()
        } catch let failure as TuistFormulaEmitter.Failure {
            return failed(.manifestUnreadable(path: "\(projectFolder)/Project.swift", reason: failure.description), specs: specs)
        }
        let notices = config.ignored.map { "Tuist.swift: \($0) changes nothing Semel builds" } + graph.notices
        let names = graph.projects.map(\.description.name).joined(separator: ", ")
        if !notices.isEmpty {
            NodeNotice.post("Tuist project \(names): " + notices.joined(separator: "; "))
        }
        let log = (["converted \(names) for \(sdk), \(configurationName)"] + notices).joined(separator: "\n")
        return .init(outputValues: [Self.formulaOutput: .value(try formula.intern()),
                                    Self.infoLog: .value(try log.intern())],
                     inputWireSpecs: specs)
    }

    /// The folders of a workspace's projects: each path or glob of its manifest matched
    /// against the folders below where it starts that hold a `Project.swift`, as Tuist
    /// expands them; nil while those trees have not arrived.
    func workspaceProjects(_ workspace: TuistWorkspaceDescription, input: ProcessInput, specs: inout Specs) throws -> [String]? {
        let folder = try projectFolder
        let root = try root
        var starts: [(glob: TuistGlob, start: String)] = []
        for path in workspace.projects {
            let glob = TuistGlob(pattern: TuistGraphEmitter.relative(path, from: folder, root: root))
            let start = TuistFormulaEmitter.normalized(glob.fixedPrefix.isEmpty ? folder : "\(folder)/\(glob.fixedPrefix)")
            starts.append((glob, start))
            specs[Self.folders]?[start] = .folderTree(at: start)
        }
        let values = input.inputValues[Self.folders] ?? [:]
        guard starts.allSatisfy({ Self.hasSettled(values[$0.start]) }) else {
            return nil
        }
        let trees = FolderTreeWalk.trees(in: input, port: Self.folders)
        var found: [String] = []
        for project in starts {
            guard let tree = trees[project.start] else {
                continue
            }
            for (path, manifest) in try tree.folderManifests(at: project.start).sorted(by: { $0.key < $1.key })
            where manifest.entries.contains(where: { $0.isPinned && !$0.isFolder && $0.name == "Project.swift" })
                && project.glob.matches(TuistFormulaEmitter.relative(path, to: folder)) && !found.contains(path) {
                found.append(path)
            }
        }
        return found
    }

    /// Where Tuist keeps a root's own Tuist files, and the helpers in it.
    static let tuistFolderName = "Tuist"
    static let helpersFolderName = "ProjectDescriptionHelpers"

    static func hasSettled(_ value: NodeValue?) -> Bool {
        switch value {
        case nil, .noValue(.pending), .noValue(.initializing):
            return false
        default:
            return true
        }
    }

    static func waiting(specs: Specs) -> ProcessOutput {
        .init(outputValues: [formulaOutput: .noValue(reason: .pending), infoLog: .noValue(reason: .pending)],
              inputWireSpecs: specs)
    }

    /// A loader's error document says what went wrong; this node's outputs only follow it.
    static func inError(specs: Specs) -> ProcessOutput {
        .init(outputValues: [formulaOutput: .noValue(reason: .inputInError), infoLog: .noValue(reason: .inputInError)],
              inputWireSpecs: specs)
    }

    private func failed(_ condition: ErrorCondition, specs: Specs) -> ProcessOutput {
        let reason = (try? ErrorDocument.engine(condition, subject: errorSubject(input: nil)).asReason()) ?? .inputInError
        return .init(outputValues: [Self.formulaOutput: .noValue(reason: reason), Self.infoLog: .noValue(reason: reason)],
                     inputWireSpecs: specs)
    }
}

