//
//  TuistGraphEmitter.swift
//  SemelTuist
//
//  Every project a Tuist root reaches — a workspace's, and each one a target names with
//  `.project(target:path:)` — as one formula: each project's targets made `AppleTarget`s
//  by `TuistFormulaEmitter`, the dependencies between them wired across projects as the
//  build of the workspace Tuist generates wires them, and `AppleTargetEmitter` writing it.
//
//  What `tuist generate` and xcodebuild do with the dependencies, which this reproduces:
//  every product of a workspace lands in one products folder, where a target finds a
//  framework or library of another project by its file name, as one of its own; an
//  application links every static framework and static library its dependencies reach,
//  however deep and in whichever project, flattened; a static target that depends on
//  another static target compiles against it and links nothing, leaving it to whatever
//  links them both.

import Foundation
import SemelApple
import SemelNodeKit

struct TuistGraphEmitter {

    /// One project of the graph: its folder in the input file system, what its manifest
    /// describes, and what the trees of its globs hold, relative to its folder.
    struct Project {
        let folder: String
        let description: TuistProjectDescription
        let listing: TuistFormulaEmitter.Listing
    }

    /// A target of the graph, by its project's folder and its name.
    struct Reference: Hashable, Comparable {
        let folder: String
        let name: String

        static func < (lhs: Reference, rhs: Reference) -> Bool {
            (lhs.folder, lhs.name) < (rhs.folder, rhs.name)
        }
    }

    let root: String
    let sdk: String
    let configurationName: String
    /// The language mode a target that names none is compiled in (`Tuist.swift`).
    let swiftVersion: String
    var projects: [Project] = []

    /// What the build leaves out, for the converter to say.
    private(set) var notices: [String] = []

    init(root: String, sdk: String, configurationName: String, swiftVersion: String) {
        self.root              = root
        self.sdk               = sdk
        self.configurationName = configurationName
        self.swiftVersion      = swiftVersion
    }

    // MARK: - Paths

    /// A manifest path relative to the folder of the manifest that names it.
    static func relative(_ path: TuistPath, from folder: String, root: String) -> String {
        switch path.anchor {
        case .manifest:
            return TuistFormulaEmitter.normalized(path.path)
        case .root:
            return TuistFormulaEmitter.normalized("\(TuistFormulaEmitter.relative(root, to: folder))/\(path.path)")
        case .currentFile:
            let caller = path.callerPath.flatMap { Path($0).deletingLastComponent?.string } ?? folder
            return TuistFormulaEmitter.normalized("\(TuistFormulaEmitter.relative(caller, to: folder))/\(path.path)")
        }
    }

    /// The folder of the project a `.project(target:path:)` of the project in `folder` names.
    static func folder(of path: TuistPath, from folder: String, root: String) -> String {
        let relative = relative(path, from: folder, root: root)
        return TuistFormulaEmitter.normalized(relative.isEmpty ? folder : "\(folder)/\(relative)")
    }

    // MARK: - Each project's front end

    /// The front end over the project in `folder`, in the configuration the build is for.
    func emitter(for project: Project) throws -> TuistFormulaEmitter {
        let configurations = project.description.resolvedSettings.configurations
        guard let configuration = configurations.first(where: { $0.name == configurationName }) else {
            throw TuistFormulaEmitter.Failure.noSuchConfiguration(project: project.description.name, configuration: configurationName,
                                                                  available: configurations.map(\.name))
        }
        return TuistFormulaEmitter(project: project.description,
                                   build: .init(root: root, projectFolder: project.folder, configuration: configuration,
                                                sdk: sdk, swiftVersion: swiftVersion),
                                   listing: project.listing)
    }

    /// The folders the globs of `project`'s targets built for the SDK start in, which the
    /// converter walks before the formula can be written.
    func globRoots(of project: TuistProjectDescription, folder: String) -> [String] {
        let configuration = project.resolvedSettings.configurations.first ?? TuistSettings.projectDefault.configurations[0]
        let probe = TuistFormulaEmitter(project: project,
                                        build: .init(root: root, projectFolder: folder, configuration: configuration,
                                                     sdk: sdk, swiftVersion: swiftVersion),
                                        listing: .init())
        return probe.globRoots()
    }

    // MARK: - Dependencies

    func project(in folder: String) -> Project? {
        projects.first { $0.folder == folder }
    }

    /// The target `reference` names, or the failure that names what is missing.
    func target(_ reference: Reference, namedBy dependent: String) throws -> (project: Project, target: TuistTarget) {
        guard let project = project(in: reference.folder) else {
            throw TuistFormulaEmitter.Failure.unknownProject(target: dependent, folder: reference.folder)
        }
        guard let target = project.description.targets.first(where: { $0.name == reference.name }) else {
            throw TuistFormulaEmitter.Failure.unknownDependency(target: dependent, dependency: reference.name)
        }
        return (project, target)
    }

    /// The target a dependency of the target in `folder` names, if it names one.
    func reference(of dependency: TuistDependency, from folder: String) -> Reference? {
        switch dependency {
        case .target(let name):
            return Reference(folder: folder, name: name)
        case .project(let name, let path):
            return Reference(folder: Self.folder(of: path, from: folder, root: root), name: name)
        case .sdk:
            return nil
        }
    }

    /// The static targets `reference` reaches, depth first, each once: its own and theirs,
    /// across projects.
    func staticClosure(of reference: Reference, visiting: [Reference] = []) throws -> [Reference] {
        guard !visiting.contains(reference) else {
            throw TuistFormulaEmitter.Failure.dependencyCycle(target: reference.name)
        }
        let (_, target) = try self.target(reference, namedBy: visiting.last?.name ?? reference.name)
        var result: [Reference] = []
        for dependency in target.dependencies {
            guard let dependedOn = self.reference(of: dependency, from: reference.folder) else {
                continue
            }
            let (_, dependedOnTarget) = try self.target(dependedOn, namedBy: target.name)
            guard dependedOnTarget.product.isStatic else {
                continue
            }
            for found in [dependedOn] + (try staticClosure(of: dependedOn, visiting: visiting + [reference]))
            where !result.contains(found) {
                result.append(found)
            }
        }
        return result
    }

    /// The stem of every built target's funcs: its name, unless a target of another
    /// project has it too, when its project's name goes before it.
    func stems(of built: [Reference]) throws -> [Reference: String] {
        var counts: [String: Int] = [:]
        for reference in built {
            counts[reference.name, default: 0] += 1
        }
        var stems: [Reference: String] = [:]
        for reference in built {
            let projectName = project(in: reference.folder)?.description.name ?? ""
            stems[reference] = FormulaIdentifier.sanitized((counts[reference.name] ?? 0) > 1 ? "\(projectName)_\(reference.name)" : reference.name)
        }
        return stems
    }

    // MARK: - The formula

    mutating func formula() throws -> String {
        var emitters: [String: TuistFormulaEmitter] = [:]
        var built: [Reference] = []
        for project in projects {
            let emitter = try emitter(for: project)
            emitters[project.folder] = emitter
            for target in project.description.targets where emitter.isBuilt(target) {
                built.append(Reference(folder: project.folder, name: target.name))
            }
        }
        guard !built.isEmpty else {
            throw TuistFormulaEmitter.Failure.noTargetForSDK(sdk: sdk, targets: projects.flatMap { $0.description.targets.map(\.name) })
        }
        let stems = try stems(of: built)

        // What is said about each project: the manifest's own unsupported keys, the
        // targets not built, the dependencies not linked.
        for project in projects {
            guard let emitter = emitters[project.folder] else {
                continue
            }
            let name = project.description.name
            notices += project.description.unsupported.map { "\(name): \($0) is not built by Semel yet" }
            for target in project.description.targets where !emitter.isBuilt(target) {
                notices.append("\(name): target \(target.name) (\(target.product.rawValue)) is not built for \(sdk) yet")
            }
            for target in project.description.targets where emitter.isBuilt(target) {
                for dependency in target.dependencies {
                    guard let dependedOn = reference(of: dependency, from: project.folder) else {
                        continue
                    }
                    let (_, dependedOnTarget) = try self.target(dependedOn, namedBy: target.name)
                    if !dependedOnTarget.product.isStatic {
                        notices.append("\(name): target \(target.name): its dependency \(dependedOn.name) "
                                       + "(\(dependedOnTarget.product.rawValue)) is not linked yet")
                    }
                }
            }
            let hasResources = project.description.targets.contains { emitter.isBuilt($0) && !$0.resources.isEmpty }
            if hasResources && (!project.description.disablesBundleAccessors || !project.description.disablesSynthesizedResourceAccessors) {
                notices.append("\(name): Tuist's synthesized accessors (TuistBundle+, TuistAssets+, TuistStrings+) are not generated yet")
            }
        }

        // A Tuist target compiles no C-family source, so no compile here loads a module and
        // the project's `clang.preprocessor` settings go unread: the default, explicit.
        let layer = AppleTargetEmitter(build: .init(root: root, configuration: configurationName, sdk: sdk, explicitModules: true))
        let names = projects.map(\.description.name).joined(separator: ", ")
        var blocks = ["// Written by TuistProjectConverter: \(names), \(configurationName), \(sdk)."]
        for reference in built {
            guard var emitter = emitters[reference.folder] else {
                continue
            }
            let (_, target) = try self.target(reference, namedBy: reference.name)
            guard let product = TuistFormulaEmitter.product(of: target) else {
                continue
            }
            var appleTarget = try emitter.appleTarget(for: target, product: product)
            appleTarget.functionStem = stems[reference] ?? FormulaIdentifier.sanitized(reference.name)
            // The static targets it reaches, in whichever project: compiled against, and —
            // for an application — linked in, with what the SDK gives each of them.
            let closure = try staticClosure(of: reference)
            for dependency in closure {
                guard let dependencyEmitter = emitters[dependency.folder] else {
                    continue
                }
                let (_, dependencyTarget) = try self.target(dependency, namedBy: target.name)
                appleTarget.staticDependencies.append(
                    AppleTarget.StaticDependency(functionStem: stems[dependency] ?? FormulaIdentifier.sanitized(dependency.name),
                                                 moduleName: dependencyEmitter.moduleName(of: dependencyTarget)))
                if !product.isStatic {
                    dependencyEmitter.addSDKLinks(of: dependencyTarget, to: &appleTarget)
                }
            }
            emitters[reference.folder] = emitter
            // A static target's archive is no product (decision 5): its module and objects
            // reach what links it, and nothing else.
            guard product.isStatic else {
                blocks += try layer.applicationBlocks(.init(application: appleTarget))
                continue
            }
            blocks += try layer.staticLibraryBlocks(for: appleTarget)
        }
        for emitter in emitters.sorted(by: { $0.key < $1.key }).map(\.value) {
            notices += emitter.notices
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }
}
