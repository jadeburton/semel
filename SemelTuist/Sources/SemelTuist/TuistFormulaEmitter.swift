//
//  TuistFormulaEmitter.swift
//  SemelTuist
//
//  A Tuist project as formula text: what `tuist generate` would make of the manifest —
//  its settings, its generated Info.plist, its globs expanded — built by the nodes Semel
//  builds an Xcode project's targets with (`SwiftCompiler`, `SwiftLinker`,
//  `AssetCatalogCompiler`, `InfoPlistBuilder`, `TreeBuilder`, `TreeMerger`). The formula
//  names them, and the registry finds them when it is read; this package links neither
//  SemelSwift nor SemelApple.
//
//  Milestone 1 builds an application for one Apple platform and the static frameworks and
//  static libraries it depends on, from Swift sources, with its asset catalogs, its plain
//  and localized resources and its folder references. What a manifest asks for beyond
//  that is said in a notice (`notices`), and the build goes on without it.

import Foundation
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

    /// Whether `target` is one this formula builds: for the SDK's platform, and a product
    /// milestone 1 builds.
    func isBuilt(_ target: TuistTarget) -> Bool {
        TuistBuildSettings.platform(of: target) == Self.platform(ofSDK: build.sdk)
            && (target.product == .app || target.product.isStatic)
    }

    // MARK: - A target's identity

    /// What every part of a target's build agrees on, from its evaluated settings.
    struct Identity {
        let name: String
        let functionName: String
        let productName: String
        let moduleName: String
        let bundleIdentifier: String
        let deploymentTarget: String
        let triple: String
        let deviceFamilies: [Int]
        let settings: [String: String]

        var targetDevices: String {
            let devices = deviceFamilies.compactMap { $0 == 1 ? "iphone" : $0 == 2 ? "ipad" : nil }
            return devices.isEmpty ? "iphone,ipad" : devices.joined(separator: ",")
        }
    }

    func identity(of target: TuistTarget) -> Identity {
        let infoPlistPath: String?
        switch target.infoPlist {
        case .file(let path):                  infoPlistPath = path.path
        case .dictionary, .extendingDefault:   infoPlistPath = TuistGeneratedInfoPlist.derivedPath(targetName: target.name)
        case .variable(let setting):           infoPlistPath = setting
        case nil:                              infoPlistPath = nil
        }
        let projectLevel = TuistBuildSettings.projectLevel(project: project, configuration: build.configuration)
        let targetLevel  = TuistBuildSettings.targetLevel(target: target, project: project,
                                                          configuration: build.configuration, infoPlistPath: infoPlistPath)
        let packageType = TuistGeneratedInfoPlist.packageType(of: target.product) ?? ""
        let provided = ["TARGET_NAME": target.name,
                        "PROJECT_NAME": project.name,
                        "DEVELOPMENT_LANGUAGE": "en",
                        "EXECUTABLE_NAME": "$(EXECUTABLE_PREFIX)$(PRODUCT_NAME)",
                        "EXECUTABLE_PREFIX": "",
                        "PRODUCT_MODULE_NAME": "$(PRODUCT_NAME:c99extidentifier)",
                        "PRODUCT_BUNDLE_PACKAGE_TYPE": packageType,
                        "PLATFORM_NAME": build.sdk,
                        "LOCAL_LIBRARY_DIR": "/Library",
                        "CONFIGURATION": build.configuration.name]
        let settings = TuistBuildSettings.evaluated(project: projectLevel, target: targetLevel, provided: provided)
        let productName = settings["PRODUCT_NAME"] ?? target.resolvedProductName
        let deploymentKey = build.sdk.hasPrefix("macosx") ? "MACOSX_DEPLOYMENT_TARGET" : "IPHONEOS_DEPLOYMENT_TARGET"
        // Xcode's default deployment target is the SDK's own; Semel's Xcode converter takes
        // 17.0 where a project names none, and so does this one.
        let deployment = settings[deploymentKey] ?? "17.0"
        let triple: String
        switch build.sdk {
        case "iphonesimulator": triple = "arm64-apple-ios\(deployment)-simulator"
        case "iphoneos":        triple = "arm64-apple-ios\(deployment)"
        default:                triple = "arm64-apple-macosx\(deployment)"
        }
        let families = (settings["TARGETED_DEVICE_FAMILY"] ?? "").split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        return Identity(name:             target.name,
                        functionName:     FormulaIdentifier.sanitized(target.name),
                        productName:      productName,
                        moduleName:       settings["PRODUCT_MODULE_NAME"] ?? TuistBuildSettings.c99ExtendedIdentifier(productName),
                        bundleIdentifier: settings["PRODUCT_BUNDLE_IDENTIFIER"] ?? target.bundleId,
                        deploymentTarget: deployment,
                        triple:           triple,
                        deviceFamilies:   families,
                        settings:         settings)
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
        let up = Array(repeating: Substring(".."), count: folderParts.count - common)
        return (up + pathParts[common...]).joined(separator: "/")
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

    /// The folders a resource is taken whole as, by extension (`AbsolutePath.isOpaqueDirectory`).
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

    // MARK: - Resources

    /// Where each of a target's resources goes.
    struct Resources {
        var catalogs: [String] = []
        /// Files copied, by the path in the bundle, each with its path in the project.
        var copied: [(bundlePath: String, path: String)] = []
        /// Folders copied whole under their own name.
        var folders: [String] = []
    }

    mutating func resources(of target: TuistTarget) -> Resources {
        var result = Resources()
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
                result.folders.append(relativePath(path))
            }
        }
        for item in items.sorted() {
            let name = (item as NSString).lastPathComponent
            let pathExtension = (name as NSString).pathExtension.lowercased()
            if pathExtension == "xcassets" {
                result.catalogs.append(item)
                continue
            }
            if Self.opaqueExtensions.contains(pathExtension) || ["xcstrings", "storyboard", "xib", "intentdefinition"].contains(pathExtension) {
                notices.append("target \(target.name): \(item) is a resource milestone 1 does not build")
                continue
            }
            let parent = (item as NSString).deletingLastPathComponent
            let bundlePath = (parent as NSString).pathExtension == "lproj"
                ? "\((parent as NSString).lastPathComponent)/\(name)"
                : name
            result.copied.append((bundlePath, item))
        }
        return result
    }

    // MARK: - Dependencies

    /// The static targets `target` links, depth first, each once: its own and theirs.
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

    // MARK: - The formula

    mutating func formula() throws -> String {
        let built = project.targets.filter(isBuilt)
        guard !built.isEmpty else {
            throw Failure.noTargetForSDK(sdk: build.sdk, targets: project.targets.map(\.name))
        }
        for target in project.targets where !isBuilt(target) {
            notices.append("target \(target.name) (\(target.product.rawValue)) is not built for \(build.sdk) by milestone 1")
        }
        for target in built {
            for dependency in target.dependencies {
                guard case .target(let name) = dependency,
                      let dependedOn = project.targets.first(where: { $0.name == name }),
                      !dependedOn.product.isStatic else {
                    continue
                }
                notices.append("target \(target.name): its dependency \(name) (\(dependedOn.product.rawValue)) is not linked by milestone 1")
            }
        }
        if !project.disablesBundleAccessors || !project.disablesSynthesizedResourceAccessors,
           built.contains(where: { !$0.resources.isEmpty }) {
            notices.append("Tuist's synthesized accessors (TuistBundle+, TuistAssets+, TuistStrings+) are not generated by milestone 1")
        }

        var blocks = ["// Written by TuistProjectConverter: \(project.name), \(build.configuration.name), \(build.sdk)."]
        for target in built {
            blocks += try targetBlocks(target)
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    /// The compile of `target`'s Swift, and for an application its bundle's products; for
    /// a static target its archive as the product Xcode leaves in its products folder.
    mutating func targetBlocks(_ target: TuistTarget) throws -> [String] {
        let identity = identity(of: target)
        let name = identity.functionName
        var blocks: [String] = []
        let dependencies = try staticDependencies(of: target)

        var sources: [String] = []
        for glob in target.sources {
            for file in files(matching: glob.glob, excluding: glob.excluding) where !sources.contains(file) {
                sources.append(file)
            }
        }
        let otherSources = sources.filter { !$0.hasSuffix(".swift") && Self.compiledExtensions.contains(($0 as NSString).pathExtension) }
        if !otherSources.isEmpty {
            notices.append("target \(target.name): sources milestone 1 does not compile: \(otherSources.joined(separator: ", "))")
        }
        var sourceWires = sources.filter { $0.hasSuffix(".swift") }.map {
            "            \(Self.quoted($0)): StaticFile(path: \(Self.quoted(inputPath($0)))).output"
        }

        let resources = target.product == .app ? self.resources(of: target) : Resources()
        var partials: [String] = []
        var bundleTrees: [String] = []
        if !resources.catalogs.isEmpty {
            blocks.append(assetBlock(identity: identity, catalogs: resources.catalogs))
            partials.append("'assets': assets_\(name)().partialInfoPlist")
            bundleTrees.append("'assets': assets_\(name)().files")
            sourceWires.append("            'GeneratedAssetSymbols.swift': assets_\(name)().swiftAssetSymbols")
        }

        var compilerLiterals = ["moduleName": identity.moduleName, "target": identity.triple]
        compilerLiterals.merge(Self.swiftLiterals(identity.settings)) { _, swift in swift }
        if target.product == .app {
            compilerLiterals["emitsModule"] = "false"
        }
        let moduleTrees = dependencies.map { dependency -> String in
            let dependencyIdentity = self.identity(of: dependency)
            return "            \(Self.quoted(dependencyIdentity.moduleName)): TreeBuilder(input: [\(Self.quoted("\(dependencyIdentity.moduleName).swiftmodule")): "
                 + "compiler_\(dependencyIdentity.functionName)().swiftmodule]).files"
        }
        blocks.append(
            "func compiler_\(name)() =\n" +
            "    SwiftCompiler(\n" +
            "        configuration: ['config': \(configuration(namespace: Self.swiftCompilerNamespace, literals: compilerLiterals))]" +
            Self.wires("extraSourceFiles", sourceWires) +
            Self.wires("moduleTrees", moduleTrees) +
            "\n    )")

        guard target.product == .app else {
            let archive = target.product == .staticLibrary
                ? "lib\(identity.productName).a"
                : "\(identity.productName).framework/\(identity.productName)"
            let literals = ["linkage": "staticArchive", "outputName": (archive as NSString).lastPathComponent, "target": identity.triple]
            blocks.append(
                "product \(Self.quoted(archive)) =\n" +
                "    SwiftLinker(\n" +
                "        configuration: ['config': \(configuration(namespace: Self.swiftLinkerNamespace, literals: literals))],\n" +
                "        objectTrees: [\(Self.quoted("\(identity.moduleName) objects")): compiler_\(name)().objects]\n" +
                "    ).output")
            return blocks
        }

        // ── the executable ───────────────────────────────────────────────────
        var linkerArguments: [String] = []
        for dependency in [target] + dependencies {
            for case .sdk(let sdkName, let kind, let isOptional) in dependency.dependencies {
                linkerArguments += Self.linkerArguments(sdk: sdkName, kind: kind, isOptional: isOptional)
            }
        }
        if identity.settings["DEAD_CODE_STRIPPING"] == "YES" {
            linkerArguments += ["-Xlinker", "-dead_strip"]
        }
        var linkerLiterals = ["linkage": "executable", "outputName": identity.productName, "target": identity.triple]
        if !linkerArguments.isEmpty {
            linkerLiterals["arguments"] = linkerArguments.joined(separator: ",")
        }
        let objectTrees = ["            \(Self.quoted("\(identity.moduleName) objects")): compiler_\(name)().objects"]
            + dependencies.map { dependency in
                let dependencyIdentity = self.identity(of: dependency)
                return "            \(Self.quoted("\(dependencyIdentity.moduleName) objects")): compiler_\(dependencyIdentity.functionName)().objects"
            }
        blocks.append(
            "func executable_\(name)() =\n" +
            "    SwiftLinker(\n" +
            "        configuration: ['config': \(configuration(namespace: Self.swiftLinkerNamespace, literals: linkerLiterals))]" +
            Self.wires("objectTrees", objectTrees) +
            "\n    )")

        // ── the Info.plist ───────────────────────────────────────────────────
        blocks.append(try infoPlistBlock(target: target, identity: identity, partials: partials))

        // ── the bundle ───────────────────────────────────────────────────────
        let bundle = "\(identity.productName).app"
        blocks.append("product \(Self.quoted("\(bundle)/\(identity.productName)")) = executable_\(name)().output")
        blocks.append("product \(Self.quoted("\(bundle)/Info.plist")) = infoPlist_\(name)().plist")
        blocks.append("product \(Self.quoted("\(bundle)/PkgInfo")) = infoPlist_\(name)().pkgInfo")
        if !resources.copied.isEmpty {
            let files = resources.copied.map {
                "        \(Self.quoted($0.bundlePath)): StaticFile(path: \(Self.quoted(inputPath($0.path)))).output"
            }
            bundleTrees.append("'resources': TreeBuilder(input: [\n" + files.joined(separator: ",\n") + "\n    ]).files")
        }
        for (index, folder) in resources.folders.enumerated() {
            bundleTrees.append("'folder\(index)': FolderTreeBuilder(under: \(Self.quoted((folder as NSString).lastPathComponent)), "
                               + "folder: ['folder': Folder(path: \(Self.quoted(inputPath(folder)))).manifest]).files")
        }
        if !bundleTrees.isEmpty {
            blocks.append("product \(Self.quoted("\(bundle)/")) = TreeMerger(input: [\n    " + bundleTrees.joined(separator: ",\n    ") + "\n]).files")
        }
        return blocks
    }

    /// The extensions of sources Xcode compiles that milestone 1 does not.
    static let compiledExtensions: Set<String> = ["m", "mm", "cpp", "c++", "cc", "c", "d", "s", "intentdefinition", "metal",
                                                  "mlmodel", "clp", "proto"]

    /// How a dependency on the SDK is linked: a framework by name, weakly when optional; a
    /// library by its name without `lib` and the extension.
    static func linkerArguments(sdk name: String, kind: TuistDependency.SDKKind, isOptional: Bool) -> [String] {
        switch kind {
        case .framework:
            let frameworkName = (name as NSString).deletingPathExtension
            return [isOptional ? "-weak_framework" : "-framework", frameworkName]
        case .library, .swiftLibrary:
            var libraryName = (name as NSString).deletingPathExtension
            if libraryName.hasPrefix("lib") {
                libraryName.removeFirst("lib".count)
            }
            return ["-l\(libraryName)"]
        }
    }

    /// What a target's Swift settings tell `SwiftCompiler`: the language mode, the
    /// compilation conditions, the optimisation, `OTHER_SWIFT_FLAGS` as they stand.
    static func swiftLiterals(_ settings: [String: String]) -> [String: String] {
        var literals: [String: String] = [:]
        if let version = settings["SWIFT_VERSION"], let major = version.split(separator: ".").first, !major.isEmpty {
            literals["languageMode"] = String(major)
        }
        let defines = (settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"] ?? "").split(separator: " ").map(String.init)
        if !defines.isEmpty {
            literals["defines"] = defines.joined(separator: ",")
        }
        switch settings["SWIFT_OPTIMIZATION_LEVEL"] {
        case "-O":     literals["optimisationLevel"] = "speed"
        case "-Osize": literals["optimisationLevel"] = "size"
        default:       break
        }
        if settings["SWIFT_COMPILATION_MODE"] == "wholemodule" {
            literals["compilationMode"] = "wholeModule"
        }
        let flags = (settings["OTHER_SWIFT_FLAGS"] ?? "").split(separator: " ").map(String.init)
        if !flags.isEmpty, let encoded = try? JSONSerialization.data(withJSONObject: flags, options: [.withoutEscapingSlashes]) {
            literals["unsafeFlags"] = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "'", with: "\\u0027")
        }
        return literals
    }

    /// The target's asset catalogs, compiled as Xcode compiles them for the settings
    /// Tuist's defaults give an application: its icon and accent colour named, and the
    /// Swift symbols for its colours and images generated, as Xcode does unless a target
    /// turns them off.
    func assetBlock(identity: Identity, catalogs: [String]) -> String {
        var literals = ["platform": build.sdk,
                        "minimumDeploymentTarget": identity.deploymentTarget,
                        "targetDevices": identity.targetDevices]
        if let appIcon = identity.settings["ASSETCATALOG_COMPILER_APPICON_NAME"], !appIcon.isEmpty {
            literals["appIcon"] = appIcon
        }
        if let accentColor = identity.settings["ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME"], !accentColor.isEmpty {
            literals["accentColor"] = accentColor
        }
        if (identity.settings["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS"] ?? "YES") == "YES" {
            literals["swiftAssetSymbols"] = "YES"
            literals["assetSymbolBundleIdentifier"] = identity.settings["ASSETCATALOG_COMPILER_BUNDLE_IDENTIFIER"] ?? identity.bundleIdentifier
            literals["swiftAssetSymbolExtensions"] = identity.settings["ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS"] ?? "NO"
            literals["assetSymbolFrameworks"] = identity.settings["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOL_FRAMEWORKS"] ?? "SwiftUI UIKit AppKit"
        }
        let catalogWires = catalogs.map {
            "            \(Self.quoted(($0 as NSString).lastPathComponent)): Folder(path: \(Self.quoted(inputPath($0)))).manifest"
        }
        return "func assets_\(identity.functionName)() =\n" +
               "    AssetCatalogCompiler(\n" +
               "        configuration: ['config': \(configuration(namespace: Self.assetCatalogCompilerNamespace, literals: literals))]" +
               Self.wires("catalogs", catalogWires) +
               "\n    )"
    }

    /// The target's Info.plist: the project's own file, or the entries Tuist generates,
    /// with what Xcode's processing adds for the platform over either, and actool's.
    func infoPlistBlock(target: TuistTarget, identity: Identity, partials: [String]) throws -> String {
        var keys: [String: TuistPlistValue] = [:]
        var base = ""
        switch target.infoPlist {
        case .file(let path):
            base = "        base: ['base': StaticFile(path: \(Self.quoted(inputPath(relativePath(path))))).output],\n"
        case .dictionary(let entries):
            keys = entries
        case .extendingDefault(let entries):
            keys = TuistGeneratedInfoPlist.defaultContent(target: target, extendedWith: entries) ?? [:]
        case .variable, nil:
            // A plist a setting names is said by the loader; Tuist's defaults stand in.
            keys = TuistGeneratedInfoPlist.defaultContent(target: target, extendedWith: [:]) ?? [:]
        }
        keys.merge(TuistGeneratedInfoPlist.processingKeys(sdk: build.sdk, deploymentTarget: identity.deploymentTarget,
                                                 deviceFamilies: identity.deviceFamilies)) { _, processing in processing }
        let keysJSON = try Self.json(keys.mapValues(\.propertyListObject))
        let settingsJSON = try Self.json(identity.settings)
        return "func infoPlist_\(identity.functionName)() =\n" +
               "    InfoPlistBuilder(\n" +
               "        keys: '\(keysJSON)',\n" +
               "        buildSettings: '\(settingsJSON)',\n" +
               base +
               "        partials: [\(partials.joined(separator: ", "))]\n" +
               "    )"
    }

    // MARK: - Text

    static let swiftCompilerNamespace        = "swift.compiler"
    static let swiftLinkerNamespace          = "swift.linker"
    static let assetCatalogCompilerNamespace = "apple.assetCatalogCompiler"

    /// A path relative to the project's folder, as the input file system names it.
    func inputPath(_ relative: String) -> String {
        relative.isEmpty ? build.projectFolder : Self.normalized("\(build.projectFolder)/\(relative)")
    }

    /// The settings `namespace` selects from the build's two files, with `literals` laid
    /// over them, as Semel's other converters write it.
    func configuration(namespace: String, literals: [String: String]) -> String {
        let settings = "ConfigMerger(base: ['machine': StaticFile(path: \(Self.quoted("\(build.root)/semel.machine.config"))).output], "
                     + "override: ['project': StaticFile(path: \(Self.quoted("\(build.root)/semel.config"))).output]).output"
        let selector = "ConfigFilter(prefix: '\(namespace)', input: ['config': \(settings)]).output"
        guard !literals.isEmpty else {
            return selector
        }
        let rendered = literals.sorted { $0.key < $1.key }.map { "\($0.key): \(Self.quoted($0.value))" }.joined(separator: ", ")
        return "ConfigMerger(base: ['settings': \(selector)], override: ['literals': SettingsLiteral(\(rendered)).output]).output"
    }

    /// `,\n        port: [\n…\n        ]`, or nothing for no wires.
    static func wires(_ port: String, _ wires: [String]) -> String {
        guard !wires.isEmpty else {
            return ""
        }
        return ",\n        \(port): [\n" + wires.joined(separator: ",\n") + "\n        ]"
    }

    /// A formula string literal: delimited by whichever quote the value does not hold, as
    /// the language has no escapes.
    static func quoted(_ value: String) -> String {
        if !value.contains("'") {
            return "'\(value)'"
        }
        if !value.contains("\"") {
            return "\"\(value)\""
        }
        return "'\(value.replacingOccurrences(of: "'", with: "\u{2019}"))'"
    }

    /// A JSON dictionary fit for a single-quoted literal: keys sorted, apostrophes escaped.
    static func json(_ dictionary: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "\\u0027")
    }
}
