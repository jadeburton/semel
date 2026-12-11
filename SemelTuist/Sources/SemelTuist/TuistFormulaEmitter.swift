//
//  TuistFormulaEmitter.swift
//  SemelTuist
//
//  A Tuist project's front end to SemelApple's Apple target layer: what `tuist generate`
//  would make of the manifest — its settings as Xcode evaluates them, its generated
//  Info.plist, its globs expanded, its dependencies wired as Tuist wires them — as
//  `AppleTarget`s, which `AppleTargetEmitter` turns into formula text, the same way it
//  turns an Xcode project's targets into one (decision 1 of the Tuist design).
//
//  It builds an application for one Apple platform and the static frameworks and static
//  libraries it depends on, from Swift sources, with its asset catalogs, string catalogs,
//  plain and localized resources and folder references. What a manifest asks for beyond
//  that is said in a notice (`notices`), and the build goes on without it.

import Foundation
import SemelApple
import SemelNodeKit

struct TuistFormulaEmitter {

    /// What the formula is for.
    struct Build {
        /// The folder holding `semel.config` and `semel.machine.config`.
        let root: String
        /// The folder holding `Project.swift`, which manifest-relative paths start from.
        let projectFolder: String
        let configuration: TuistConfiguration
        /// The SDK, as `xcrun --sdk` names it: `iphonesimulator`.
        let sdk: String
    }

    /// The files and folders below the project's folder, by path relative to it: what the
    /// trees of the folders the globs start in hold.
    struct Listing {
        var files: [String] = []
        var folders: [String] = []
    }

    let project: TuistProjectDescription
    let build: Build
    let listing: Listing

    /// What a build of this manifest leaves out, for the converter to say.
    private(set) var notices: [String] = []

    init(project: TuistProjectDescription, build: Build, listing: Listing) {
        self.project = project
        self.build   = build
        self.listing = listing
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case noTargetForSDK(sdk: String, targets: [String])
        case unknownDependency(target: String, dependency: String)
        case dependencyCycle(target: String)

        var description: String {
            switch self {
            case .noTargetForSDK(let sdk, let targets):
                return "no target of the project builds for \(sdk): \(targets.joined(separator: ", "))"
            case .unknownDependency(let target, let dependency):
                return "\(target) depends on \(dependency), which the project has no target named"
            case .dependencyCycle(let target):
                return "\(target) depends on itself through its dependencies"
            }
        }
    }

    // MARK: - Platforms

    /// The platform an SDK builds for, as ProjectDescription's destinations name it.
    static func platform(ofSDK sdk: String) -> String {
        switch sdk {
        case "iphonesimulator", "iphoneos": return "iOS"
        case "appletvsimulator", "appletvos": return "tvOS"
        case "watchsimulator", "watchos": return "watchOS"
        case "xrsimulator", "xros": return "visionOS"
        default: return "macOS"
        }
    }

    /// What a Tuist product is to the layer, for the products this formula builds.
    static func product(of target: TuistTarget) -> AppleTarget.Product? {
        switch target.product {
        case .app:             return .application
        case .staticFramework: return .staticFramework
        case .staticLibrary:   return .staticLibrary
        default:               return nil
        }
    }

    /// Whether `target` is one this formula builds: for the SDK's platform, and an
    /// application or a static framework or library.
    func isBuilt(_ target: TuistTarget) -> Bool {
        TuistBuildSettings.platform(of: target) == Self.platform(ofSDK: build.sdk) && Self.product(of: target) != nil
    }

    // MARK: - Settings

    /// The target's settings as Xcode evaluates those of the project Tuist generates: the
    /// project level and the target level Tuist writes, and over them the values the
    /// generator itself knows.
    func settings(of target: TuistTarget, product: AppleTarget.Product) -> XcodeBuildSettings {
        let infoPlistPath: String?
        switch target.infoPlist {
        case .file(let path):                  infoPlistPath = path.path
        case .dictionary, .extendingDefault:   infoPlistPath = TuistGeneratedInfoPlist.derivedPath(targetName: target.name)
        case .variable(let setting):           infoPlistPath = setting
        case nil:                              infoPlistPath = nil
        }
        let projectLevel = TuistBuildSettings.projectLevel(project: project, configuration: build.configuration).mapValues(\.text)
        let targetLevel  = TuistBuildSettings.targetLevel(target: target, project: project, configuration: build.configuration,
                                                          infoPlistPath: infoPlistPath).mapValues(\.text)
        let generator = ["TARGET_NAME": target.name,
                         "PROJECT_NAME": project.name,
                         "PLATFORM_NAME": build.sdk,
                         "LOCAL_LIBRARY_DIR": "/Library",
                         "CONFIGURATION": build.configuration.name]
        return XcodeBuildSettings.evaluated(levels: [projectLevel, targetLevel, generator], product: product,
                                            developmentLanguage: "en", sdk: build.sdk, configuration: build.configuration.name)
    }

    /// The module a target's compile writes, as its settings name it.
    func moduleName(of target: TuistTarget) -> String {
        let settings = settings(of: target, product: Self.product(of: target) ?? .staticLibrary)
        return settings["PRODUCT_MODULE_NAME"] ?? FormulaIdentifier.sanitized(settings["PRODUCT_NAME"] ?? target.resolvedProductName)
    }

    // MARK: - Globs

    /// A manifest path relative to the project's folder. A path relative to the root is
    /// taken from the build's root; one relative to the file that named it, from that
    /// file's folder.
    func relativePath(_ path: TuistPath) -> String {
        let base: String
        switch path.anchor {
        case .manifest:
            return Self.normalized(path.path)
        case .root:
            base = Self.relative(build.root, to: build.projectFolder)
        case .currentFile:
            let caller = path.callerPath.flatMap { Path($0).deletingLastComponent?.string } ?? build.projectFolder
            base = Self.relative(caller, to: build.projectFolder)
        }
        return Self.normalized(base.isEmpty ? path.path : "\(base)/\(path.path)")
    }

    /// `path` relative to `folder`, both in the input file system, with `..` where it is
    /// outside it.
    static func relative(_ path: String, to folder: String) -> String {
        let pathParts = path.split(separator: "/")
        let folderParts = folder.split(separator: "/")
        var common = 0
        while common < pathParts.count, common < folderParts.count, pathParts[common] == folderParts[common] {
            common += 1
        }
        let ascents = Array(repeating: Substring(".."), count: folderParts.count - common)
        return (ascents + pathParts[common...]).joined(separator: "/")
    }

    /// `a/./b/../c` as `a/c`; a `..` past the start is kept.
    static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == "..", let last = parts.last, last != ".." {
                parts.removeLast()
                continue
            }
            parts.append(part)
        }
        return parts.joined(separator: "/")
    }

    /// The files the glob names, sorted, less those an exclusion names.
    func files(matching pattern: TuistPath, excluding: [TuistPath]) -> [String] {
        let glob = TuistGlob(pattern: relativePath(pattern))
        let exclusions = excluding.map { TuistGlob(pattern: relativePath($0)) }
        return listing.files.filter { file in
            glob.matches(file) && !exclusions.contains { $0.matches(file) || file.hasPrefix($0.pattern + "/") }
        }.sorted()
    }

    /// The folders a resource glob takes whole, by extension, as Tuist's glob unfolding
    /// collapses them (`AbsolutePath.isOpaqueDirectory`).
    static let opaqueExtensions: Set<String> = ["xcassets", "scnassets", "xcdatamodel", "xcdatamodeld", "docc", "playground",
                                                "bundle", "mlmodelc", "xcmappingmodel", "icon", "nib"]

    /// The outermost folder holding `path` that is taken whole, if any.
    static func opaqueFolder(holding path: String) -> String? {
        let parts = path.split(separator: "/")
        for index in parts.indices.dropLast() {
            let name = String(parts[index])
            if opaqueExtensions.contains((name as NSString).pathExtension.lowercased()) {
                return parts[...index].joined(separator: "/")
            }
        }
        return nil
    }

    /// A path relative to the project's folder, as the input file system names it.
    func inputPath(_ relative: String) -> String {
        relative.isEmpty ? build.projectFolder : Self.normalized("\(build.projectFolder)/\(relative)")
    }

    // MARK: - Resources

    /// Where each of an application's resources goes: each item the globs name — a file,
    /// or a folder Tuist takes whole — placed by Xcode's rule for a file its resources
    /// phase lists (`AppleFileRules`), and each folder reference copied whole.
    mutating func resources(of target: TuistTarget) -> AppleTarget.Resources {
        var result = AppleTarget.Resources()
        var items: [String] = []
        for resource in target.resources {
            switch resource {
            case .glob(let pattern, let excluding):
                for file in files(matching: pattern, excluding: excluding) {
                    let item = Self.opaqueFolder(holding: file) ?? file
                    if !items.contains(item) {
                        items.append(item)
                    }
                }
            case .folderReference(let path):
                let relative = relativePath(path)
                result.copiedFolders.append(AppleTarget.File(key: (relative as NSString).lastPathComponent, path: inputPath(relative)))
            }
        }
        for item in items.sorted() {
            let path = inputPath(item)
            if Self.opaqueExtensions.contains((item as NSString).pathExtension.lowercased()) {
                switch AppleFileRules.folderRole(at: item) {
                case .catalog:
                    result.catalogs.append(path)
                case .copiedWhole(let bundlePath):
                    result.copiedFolders.append(AppleTarget.File(key: bundlePath, path: path))
                case .group, .dataModel, .notBuilt:
                    notices.append("target \(target.name): \(item) is a resource Semel does not build yet")
                }
                continue
            }
            guard (item as NSString).pathExtension.lowercased() != "intentdefinition" else {
                notices.append("target \(target.name): \(item) is a resource Semel does not build yet")
                continue
            }
            switch AppleFileRules.resource(at: item, listedInResourcesPhase: true) {
            case .stringCatalog:
                result.stringCatalogs.append(AppleTarget.File(key: (item as NSString).lastPathComponent, path: path))
            case .interfaceBuilder:
                notices.append("target \(target.name): \(item) is a resource Semel does not build yet")
            case .copied(let bundlePath):
                result.copiedFiles.append(AppleTarget.File(key: bundlePath, path: path))
            case .ignored:
                continue
            }
        }
        return result
    }

    // MARK: - Dependencies

    /// The static targets `target` reaches, depth first, each once: its own and theirs. An
    /// application links them all, flattened; a static target compiles against them and
    /// links none, as Tuist leaves a static target's static dependencies to whatever links it.
    func staticDependencies(of target: TuistTarget, visiting: [String] = []) throws -> [TuistTarget] {
        guard !visiting.contains(target.name) else {
            throw Failure.dependencyCycle(target: target.name)
        }
        var result: [TuistTarget] = []
        for dependency in target.dependencies {
            guard case .target(let name) = dependency else {
                continue
            }
            guard let dependedOn = project.targets.first(where: { $0.name == name }) else {
                throw Failure.unknownDependency(target: target.name, dependency: name)
            }
            guard dependedOn.product.isStatic else {
                continue
            }
            for found in [dependedOn] + (try staticDependencies(of: dependedOn, visiting: visiting + [target.name]))
            where !result.contains(where: { $0.name == found.name }) {
                result.append(found)
            }
        }
        return result
    }

    // MARK: - The targets

    /// `target` as the layer builds it: its Swift sources from its globs, its settings, the
    /// static targets it compiles against and — an application — links, the SDK's
    /// frameworks and libraries they name, and an application's resources and Info.plist.
    mutating func appleTarget(for target: TuistTarget, product: AppleTarget.Product) throws -> AppleTarget {
        let settings = settings(of: target, product: product)
        let productName = settings["PRODUCT_NAME"] ?? target.resolvedProductName
        let fileName: String
        switch product {
        case .staticFramework: fileName = "\(productName).framework"
        case .staticLibrary:   fileName = "lib\(productName).a"
        default:               fileName = "\(productName).app"
        }
        var appleTarget = AppleTarget(name: target.name, product: product, productFileName: fileName,
                                      projectFolder: build.projectFolder, settings: settings)

        var sources: [String] = []
        for glob in target.sources {
            for file in files(matching: glob.glob, excluding: glob.excluding) where !sources.contains(file) {
                sources.append(file)
            }
        }
        let otherSources = sources.filter { !$0.hasSuffix(".swift") && Self.compiledExtensions.contains(($0 as NSString).pathExtension) }
        if !otherSources.isEmpty {
            notices.append("target \(target.name): sources Semel does not compile yet: \(otherSources.joined(separator: ", "))")
        }
        appleTarget.swiftSources = sources.filter { $0.hasSuffix(".swift") }.map { AppleTarget.File(key: $0, path: inputPath($0)) }

        let dependencies = try staticDependencies(of: target)
        appleTarget.staticDependencies = dependencies.map {
            AppleTarget.StaticDependency(functionStem: FormulaIdentifier.sanitized($0.name), moduleName: moduleName(of: $0))
        }
        // What the SDK gives: the target's own, and for a target that links its static
        // dependencies, theirs, which their objects need.
        for linked in product.isStatic ? [target] : [target] + dependencies {
            for case .sdk(let sdkName, let kind, let isOptional) in linked.dependencies {
                let stem = (sdkName as NSString).deletingPathExtension
                switch kind {
                case .framework where isOptional:
                    appleTarget.weakSDKFrameworks.appendIfAbsent(stem)
                case .framework:
                    appleTarget.sdkFrameworks.appendIfAbsent(stem)
                case .library, .swiftLibrary:
                    appleTarget.sdkLibraries.appendIfAbsent(stem.hasPrefix("lib") ? String(stem.dropFirst("lib".count)) : stem)
                }
            }
        }

        guard product == .application else {
            if !target.resources.isEmpty {
                notices.append("target \(target.name): the resources of a static target are not bundled yet")
            }
            return appleTarget
        }
        appleTarget.resources = resources(of: target)
        switch target.infoPlist {
        case .file(let path):
            appleTarget.infoPlistFile = inputPath(relativePath(path))
        case .dictionary(let entries):
            appleTarget.infoPlistEntries = entries
        case .extendingDefault(let entries):
            appleTarget.infoPlistEntries = TuistGeneratedInfoPlist.defaultContent(target: target, extendedWith: entries) ?? [:]
        case .variable, nil:
            // A plist a setting names is said by the loader; Tuist's defaults stand in.
            appleTarget.infoPlistEntries = TuistGeneratedInfoPlist.defaultContent(target: target, extendedWith: [:]) ?? [:]
        }
        return appleTarget
    }

    /// The extensions of sources Xcode compiles that Semel's Tuist front end does not yet.
    static let compiledExtensions: Set<String> = ["m", "mm", "cpp", "c++", "cc", "c", "d", "s", "intentdefinition", "metal",
                                                  "mlmodel", "clp", "proto"]

    // MARK: - The formula

    mutating func formula() throws -> String {
        let built = project.targets.filter(isBuilt)
        guard !built.isEmpty else {
            throw Failure.noTargetForSDK(sdk: build.sdk, targets: project.targets.map(\.name))
        }
        for target in project.targets where !isBuilt(target) {
            notices.append("target \(target.name) (\(target.product.rawValue)) is not built for \(build.sdk) yet")
        }
        for target in built {
            for dependency in target.dependencies {
                guard case .target(let name) = dependency,
                      let dependedOn = project.targets.first(where: { $0.name == name }),
                      !dependedOn.product.isStatic else {
                    continue
                }
                notices.append("target \(target.name): its dependency \(name) (\(dependedOn.product.rawValue)) is not linked yet")
            }
        }
        if !project.disablesBundleAccessors || !project.disablesSynthesizedResourceAccessors,
           built.contains(where: { !$0.resources.isEmpty }) {
            notices.append("Tuist's synthesized accessors (TuistBundle+, TuistAssets+, TuistStrings+) are not generated yet")
        }

        let emitter = AppleTargetEmitter(build: .init(root: build.root, configuration: build.configuration.name, sdk: build.sdk))
        var blocks = ["// Written by TuistProjectConverter: \(project.name), \(build.configuration.name), \(build.sdk)."]
        for target in built {
            guard let product = Self.product(of: target) else {
                continue
            }
            let appleTarget = try appleTarget(for: target, product: product)
            // A static target's archive is no product (decision 5): its module and objects
            // reach what links it, and nothing else.
            guard product.isStatic else {
                blocks += try emitter.applicationBlocks(.init(application: appleTarget))
                continue
            }
            blocks += try emitter.staticLibraryBlocks(for: appleTarget)
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }
}

extension Array where Element: Equatable {

    /// Appends `element` unless it is already there: an order-keeping set.
    mutating func appendIfAbsent(_ element: Element) {
        if !contains(element) {
            append(element)
        }
    }
}
