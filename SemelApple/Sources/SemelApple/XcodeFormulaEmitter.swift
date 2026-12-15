//
//  XcodeFormulaEmitter.swift
//  SemelApple
//
//  An Xcode project's front end to the Apple target layer: from the project, a target's
//  evaluated settings and what its folders hold, the `AppleTarget` each bundle is —
//  which files Xcode compiles and copies by its synchronized folders, its phases and its
//  exception sets — and the formula `AppleTargetEmitter` writes for them, with the
//  packages the targets link included. Pure values in, text out; the node that owns the
//  wires is `XcodeProjectConverter`.

import Foundation
import SemelNodeKit

struct XcodeFormulaEmitter {

    /// What a synchronized folder holds, as the converter has walked it: every file and
    /// every folder, relative to it.
    struct FolderListing {
        var files: [String] = []
        var folders: [String] = []
    }

    /// The build the formula is for.
    struct Build {
        /// `input:/repo`: where `semel.config` and `Dependencies/` live.
        let root: String
        /// `input:/repo`: the folder holding the `.xcodeproj`, which target folders are
        /// relative to.
        let projectFolder: String
        let configuration: String
        /// `iphonesimulator`, `iphoneos`, `macosx`.
        let sdk: String
        /// The build settings given as on `xcodebuild`'s command line, over every level of
        /// every target (`XcodeProjectConverter.buildSettingOverrides`).
        var overrides: [String: String] = [:]
        /// `clang.preprocessor.explicitModules` in the project's config, true unless it says
        /// `false` (`XcodeProjectConverter.preprocessorConfiguration`, #276).
        let explicitModules: Bool
    }

    let project: XcodeProject
    let build: Build

    /// Every local package of the project, relative to its folder: those it declares and
    /// those found in its synchronized folders (`LocalPackageSearch`).
    let localPackagePaths: [String]
    /// The framework targets of referenced projects the application links (B-77 item 4),
    /// each with the emitter over its own project.
    var builtFrameworks: [BuiltFramework] = []
    /// Whether the unit-test bundles the application hosts are built too, into its
    /// `PlugIns/` (`XcodeProjectConverter.includesTests`, B-172).
    var includesTests = false

    /// The layer that writes each target's formula, for this build.
    var targetEmitter: AppleTargetEmitter {
        AppleTargetEmitter(build: .init(root: build.root, configuration: build.configuration, sdk: build.sdk,
                                        explicitModules: build.explicitModules))
    }

    var layout: AppleTargetEmitter.BundleLayout { .init(sdk: build.sdk) }

    // MARK: - Whole project

    /// The formula for `application`, the one the build's platform picked: its bundle, with
    /// every package it and its extensions link included, and each extension the app
    /// embeds as a bundle of its own under the app's `PlugIns/`.
    func formula(for application: XcodeProject.Target,
                 settings: (XcodeProject.Target) throws -> XcodeBuildSettings,
                 listing: (String) -> FolderListing?) throws -> String {
        let extensions = Array(project.bundleTargets(of: application).dropFirst())
        // Test bundles run on the simulator; a signed build leaves them out.
        let tests = includesTests && !layout.isSigned ? project.unitTestBundles(hostedBy: application) : []
        // UI-test bundles, each in a runner copied from the simulator's platform.
        let uiTests = includesTests && build.sdk == "iphonesimulator" ? project.uiTestBundles(testing: application) : []
        var blocks: [String] = ["// Written by XcodeProjectConverter: \(application.name) and \(extensions.count) embedded extension(s)."
                                + (tests.isEmpty ? "" : " With \(tests.count) unit-test bundle(s).")
                                + (uiTests.isEmpty ? "" : " With \(uiTests.count) UI-test bundle(s).")]
        blocks += includes(for: [application] + extensions + tests + uiTests)

        func resolved(_ target: XcodeProject.Target) throws -> AppleTarget {
            try appleTarget(for: target, settings: try settings(target), listing: listing)
        }
        // The frameworks of referenced projects, each built once whoever links it.
        var bundles = AppleTargetEmitter.Application(application: try resolved(application))
        bundles.frameworks = try builtFrameworks.map { try $0.emitter.appleTarget(for: $0) }
        bundles.extensions = try extensions.map(resolved)
        bundles.unitTests = try tests.map(resolved)
        bundles.uiTests = try uiTests.map(resolved)
        // Each command-line tool of the project a copy-files phase puts into a signed bundle,
        // built and signed by itself, then copied where the phase says (B-77 item 4).
        if layout.isSigned {
            for copy in application.productCopies {
                guard let tool = project.targets.first(where: { $0.isTool && $0.productFileName == copy.fileName }),
                      let folder = layout.folder(forCopyDestination: copy.destination) else {
                    continue
                }
                bundles.tools.append((target: try resolved(tool), folder: folder))
            }
        }
        blocks += try targetEmitter.applicationBlocks(bundles)
        return blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: - Packages

    /// One include per package the target links: the package's formula brings the
    /// `modules_P()` / `objects_P()` funcs the target compiles and links against. Every
    /// local package is included, as Xcode puts every one in the workspace: a product
    /// dependency names no package, and its product is found by name among the funcs the
    /// included formulas define — `RSCoreResources` in the `RSCore` package's. A remote
    /// package is where the vendoring rule puts it, `Dependencies/<repository name>`.
    ///
    /// Xcode resolves package traits once for the whole workspace, so each conversion is
    /// told every package included here as `workspaceRoots`, the same list on each: a
    /// package reached from another is then built with the traits it has as a root, and
    /// the two formulas define its funcs alike. The remote packages are among them, as the
    /// project asks each for its defaults, as well as the local ones Xcode takes as roots.
    func includes(for targets: [XcodeProject.Target]) -> [String] {
        var folders: [String] = localPackagePaths.compactMap {
            XcodeProjectConverter.inputPath(of: $0, in: build.projectFolder)
        }
        for case .remote(_, let url) in targets.flatMap(\.packageProducts) {
            if let name = Self.repositoryName(forURL: url) {
                folders.append("\(build.root)/Dependencies/\(name)")
            }
        }
        let packages = Array(Set(folders)).sorted()
        // A lone package is its own workspace, which is what a conversion without the
        // property computes.
        let workspace = packages.count > 1 ? ", workspaceRoots: '\(packages.joined(separator: ","))'" : ""
        // A package has two configurations, and Xcode builds it in Release for every one of
        // the project's but Debug.
        let configuration = build.configuration == "Debug" ? "" : ", configuration: 'release'"
        return packages.map {
            "include funcs SwiftFormulaConverter(path: '\($0)', root: '\(build.root)'\(configuration)\(workspace)).formula"
        }
    }

    /// "https://github.com/evgenyneu/keychain-swift" -> "keychain-swift", the checkout
    /// name SwiftPM and `semel-swift prepare` use.
    static func repositoryName(forURL urlString: String) -> String? {
        DependencyLock.folderName(forRepositoryURL: urlString)
    }
    // MARK: - One target

    /// What an Xcode target makes, as the layer names it.
    static func product(of target: XcodeProject.Target) -> AppleTarget.Product {
        if target.isExtension {
            return .appExtension
        }
        if target.isTool {
            return .commandLineTool
        }
        if target.isUnitTestBundle {
            return .unitTestBundle
        }
        if target.isUITestBundle {
            return .uiTestBundle
        }
        return target.isFramework ? .framework : .application
    }

    /// One target as the layer builds it: its sources, the frameworks it compiles and
    /// links against, and its resources placed, from its synchronized folders, its phases
    /// and what it borrows from other targets' folders.
    func appleTarget(for target: XcodeProject.Target, settings: XcodeBuildSettings,
                     listing: (String) -> FolderListing?) throws -> AppleTarget {
        let projectFolder = build.projectFolder
        var appleTarget = AppleTarget(name: target.name, product: Self.product(of: target), productFileName: target.productFileName,
                                      projectFolder: projectFolder, settings: settings)
        let identity = try TargetIdentity(target: appleTarget, settings: settings, sdk: build.sdk)

        // ── sources ──────────────────────────────────────────────────────────
        // Every synchronized folder of the target is a source root: the compiler takes
        // them all on its folder port and walks each. Exceptions are relative to their
        // own folder, which is how the compiler reads an excluded path too. A target with
        // no folder of its own compiles what it borrows, and nothing else.
        // A target lists its files through groups (B-77) or owns synchronized folders;
        // either way it has to have a Swift source somewhere. A listed C-family source is
        // compiled through clang beside it, and a lexer description is turned into one by
        // lex first; a Core Data model is compiled into the bundle's resources; a
        // documentation catalog gives nothing a build uses and is passed over; any other
        // listed file that is not Swift is a build this converter cannot write yet, said
        // rather than dropped.
        let everyListedSource = target.sourcePaths(forSDK: build.sdk).filter { !AppleFileRules.isDocumentationOnly($0) }
        let listedSources  = everyListedSource.filter { $0.hasSuffix(".swift") }
        let listedCFamily  = everyListedSource.filter(AppleFileRules.isCFamilySource)
        let listedLex      = everyListedSource.filter(AppleFileRules.isLexSource)
        let listedModels   = everyListedSource.filter(AppleFileRules.isDataModel)
        let listedOther    = everyListedSource.filter {
            !$0.hasSuffix(".swift") && !AppleFileRules.isCFamilySource($0) && !AppleFileRules.isLexSource($0) && !AppleFileRules.isDataModel($0)
        }
        guard listedOther.isEmpty else {
            throw XcodeProjectError.unsupportedSources(target: target.name, files: listedOther)
        }
        // A target that runs plugins and has no source of its own — none in its folders that
        // its exceptions keep, none listed, none borrowed — would compile only what they
        // generate, and no plugin is run (B-77): said with the plugins, rather than handing
        // the compiler nothing.
        if !target.plugins.isEmpty {
            let isSource = { (path: String) in path.hasSuffix(".swift") || AppleFileRules.isCFamilySource(path) }
            let hasFolderSource = target.synchronizedFolders.contains { folder in
                (listing("\(projectFolder)/\(folder.path)") ?? FolderListing()).files.contains { file in
                    !folder.excludes(file) && isSource(file)
                }
            }
            guard hasFolderSource || !listedSources.isEmpty || !listedCFamily.isEmpty
                    || target.borrowedFiles.contains(where: isSource) else {
                throw XcodeProjectError.sourcesOnlyFromPlugins(target: target.name, plugins: target.plugins)
            }
        }
        guard !target.synchronizedFolders.isEmpty || !listedSources.isEmpty
                || target.borrowedFiles.contains(where: { $0.hasSuffix(".swift") }) else {
            throw XcodeProjectError.targetHasNoSources(target.name)
        }
        let sourceFolders = target.synchronizedFolders.map { ($0, "\(projectFolder)/\($0.path)") }
        appleTarget.sourceFolders = sourceFolders.map(\.1)
        appleTarget.excludedPaths = sourceFolders.flatMap { folder, folderPath in
            folder.excludedPaths(folders: (listing(folderPath) ?? FolderListing()).folders)
        }.sorted()
        appleTarget.packageProducts = target.packageProducts.map(\.product)
        appleTarget.objectiveC = objectiveCSources(of: target, identity: identity, in: sourceFolders, settings: settings,
                                                   listing: listing, listed: listedCFamily, lex: listedLex)
        // What the target takes from another target's folder: sources one by one on the
        // compiler, resources with the target's own. A listed file goes the same way,
        // keyed by its whole path: two groups may each hold a `View.swift`, and the key
        // is where the compiler puts the file.
        appleTarget.swiftSources = target.borrowedFiles.filter { $0.hasSuffix(".swift") }.map {
            AppleTarget.File(key: ($0 as NSString).lastPathComponent, path: "\(projectFolder)/\($0)")
        } + listedSources.map { AppleTarget.File(key: $0, path: "\(projectFolder)/\($0)") }

        // ── frameworks and libraries of the project's own tree (B-77 item 4) ──
        // A framework the frameworks phase names by its place in the project — vendored,
        // prebuilt — travels as the tree it is, links kept: compiled against, linked by
        // name, and embedded where a copy-files phase puts it. One a framework search path
        // finds without the phase naming it is compiled against and nothing more.
        let projectFrameworks = projectFrameworks(of: target, settings: settings, listing: listing)
        appleTarget.frameworks.linked = projectFrameworks.linked
        appleTarget.frameworks.searched = projectFrameworks.searched
        appleTarget.frameworks.embedded = projectFrameworks.linked.filter {
            target.embeddedFrameworks.contains(($0 as NSString).lastPathComponent)
        }
        // A framework a referenced project's target builds, as the tree that target makes:
        // compiled against, linked, and embedded like a vendored one (B-77 item 4).
        for product in target.linkedProducts {
            guard builtFrameworks.contains(where: { $0.product == product }) else {
                appleTarget.notes.append("\(product.fileName), built by \(product.targetName) in \(product.projectPath), is linked by "
                                         + "\(target.name) and not built: only a framework target of a referenced project is (B-77 item 4).")
                continue
            }
            appleTarget.frameworks.built.append(product.fileName)
            if target.embeddedFrameworks.contains(product.fileName) {
                appleTarget.frameworks.builtEmbedded.append(product.fileName)
            }
        }
        // A framework a referenced project builds that the target depends on and does not
        // link is compiled against all the same, as Xcode finds it in the products folder:
        // the tunnel assistant's `#import <SPMySQL/SPMySQL.h>` (B-77 item 4).
        for dependency in target.referencedTargetDependencies {
            guard let framework = builtFrameworks.first(where: {
                      $0.product.projectPath == dependency.projectPath && $0.product.targetName == dependency.targetName
                  }), !target.linkedProducts.contains(framework.product) else {
                continue
            }
            appleTarget.frameworks.builtCompiledAgainst.append(framework.product.fileName)
        }
        for copied in target.copiedProducts where !(layout.isSigned && project.targets.contains { $0.isTool && $0.productFileName == copied }) {
            appleTarget.notes.append("\(copied), a product of this project's own targets, is copied into \(target.name) by a phase "
                                     + "and not built: only the application, its extensions and the tools of a Mac app are (B-77 item 4).")
        }
        appleTarget.sdkFrameworks = target.frameworks
        // The SDK's libraries the frameworks phase names, `-lz` for `libz.tbd` (B-77 item 4).
        appleTarget.sdkLibraries = target.linkedFiles.sdkLibraries
        appleTarget.libraryFiles = target.linkedFiles.libraries

        // ── resources ────────────────────────────────────────────────────────
        // Each folder's listing, with the paths of what it holds, less its exceptions,
        // each file placed by `resource(at:)`: flat, as Xcode flattens a folder's files,
        // except a localized file, which keeps its `<lang>.lproj/`, and a string catalog,
        // which its compiler places. A folder Xcode takes as one item is copied whole and
        // its files are not walked for; a catalog is compiled. The target's own Info.plist
        // is the plist's base, not a resource: Xcode copies it too when no exception
        // leaves it out, with a warning on the Mac ("The Copy Bundle Resources build phase
        // contains this target's Info.plist file") and, on iOS, failing on the two files at
        // one place ("Multiple commands produce …/Info.plist").
        var catalogs: [String] = []
        var stringCatalogs: [AppleTarget.File] = []
        var interfaceDocuments: [AppleTarget.File] = []
        var plainResources: [AppleTarget.File] = []
        var wholeFolders: [AppleTarget.File] = []
        // Core Data models by their path relative to the project's folder: the sources
        // phase's, and a synchronized folder's.
        var dataModels: [String] = listedModels
        let ownInfoPlist = settings["INFOPLIST_FILE"].map(AppleTargetEmitter.projectRelativePath)
        func add(_ relativePath: String, in folderPath: String, listedInResourcesPhase: Bool = false) {
            let path = "\(folderPath)/\(relativePath)"
            switch AppleFileRules.resource(at: relativePath, listedInResourcesPhase: listedInResourcesPhase) {
            case .stringCatalog:
                stringCatalogs.append(AppleTarget.File(key: (relativePath as NSString).lastPathComponent, path: path))
            case .interfaceBuilder(let bundlePath):
                interfaceDocuments.append(AppleTarget.File(key: bundlePath, path: path))
            case .copied(let bundlePath):
                plainResources.append(AppleTarget.File(key: bundlePath, path: path))
            case .ignored:
                break
            }
        }
        for (folder, folderPath) in sourceFolders {
            let contents = listing(folderPath) ?? FolderListing()
            // Sorted, so a folder comes before what is in it and one taken whole hides
            // everything under it.
            var itemFolders: [String] = []
            for subfolder in contents.folders.sorted() where !folder.excludes(subfolder) {
                guard !itemFolders.contains(where: { subfolder.hasPrefix($0 + "/") }) else {
                    continue
                }
                switch AppleFileRules.folderRole(at: subfolder, explicitFolders: folder.explicitFolders) {
                case .group:
                    continue
                case .catalog:
                    catalogs.append("\(folderPath)/\(subfolder)")
                case .copiedWhole(let bundlePath):
                    wholeFolders.append(AppleTarget.File(key: bundlePath, path: "\(folderPath)/\(subfolder)"))
                case .dataModel:
                    dataModels.append("\(folder.path)/\(subfolder)")
                case .notBuilt:
                    break
                }
                itemFolders.append(subfolder)
            }
            for file in contents.files.sorted() where !folder.excludes(file) && "\(folder.path)/\(file)" != ownInfoPlist {
                guard !itemFolders.contains(where: { file.hasPrefix($0 + "/") }) else {
                    continue
                }
                add(file, in: folderPath)
            }
        }
        // The resources phase's own files, whatever kind of target lists them: catalogs,
        // folder references copied whole, and every other file. One inside the target's
        // own folders is already among that folder's files.
        let resourceFiles = target.resourceFiles.filter { $0.isBuilt(forSDK: build.sdk) && $0.path != ownInfoPlist }
        catalogs += resourceFiles.map(\.path).filter { AppleFileRules.folderRole(at: $0) == .catalog }
            .map { "\(projectFolder)/\($0)" }
        // A catalog another target's folder lends is compiled for the borrowing target as
        // one of its own would be: NetNewsWire's iOS Share extension borrows the app's
        // `iOS/Resources/Assets.xcassets` (B-77).
        catalogs += target.borrowedFiles.filter { AppleFileRules.folderRole(at: $0) == .catalog }
            .map { "\(projectFolder)/\($0)" }
        let folderReferences = resourceFiles.filter(\.isFolderReference).map(\.path)
        let listedResources = resourceFiles.filter { !$0.isFolderReference }.map(\.path).filter { path in
            !target.synchronizedFolders.contains { path.hasPrefix($0.path + "/") } && AppleFileRules.folderRole(at: path) == .group
        }
        for file in listedResources {
            add(file, in: projectFolder, listedInResourcesPhase: true)
        }
        // What the target borrows from another target's folder follows that folder's rule.
        for file in target.borrowedFiles where file != ownInfoPlist {
            switch AppleFileRules.folderRole(at: file) {
            case .group:
                add(file, in: projectFolder)
            case .copiedWhole(let bundlePath):
                wholeFolders.append(AppleTarget.File(key: bundlePath, path: "\(projectFolder)/\(file)"))
            case .catalog, .dataModel, .notBuilt:
                break
            }
        }
        // A localized resource borrowed as `/Localized/…` is the files in the lending
        // folder it names, which the lending folder's listing holds.
        for borrowed in target.borrowedLocalizedResources {
            let folderPath = "\(projectFolder)/\(borrowed.folder)"
            for file in (listing(folderPath) ?? FolderListing()).files.sorted() where borrowed.exception.matches(file) {
                add(file, in: folderPath)
            }
        }
        appleTarget.resources.catalogs = catalogs
        appleTarget.resources.stringCatalogs = stringCatalogs
        appleTarget.resources.interfaceDocuments = interfaceDocuments
        appleTarget.resources.copiedFiles = plainResources
        // A folder reference is copied whole, under its own name, wherever it is in the
        // project: its files travel as one tree into the bundle's resources. A folder of a
        // synchronized folder Xcode takes as one item goes the same way, at the place a
        // file there would have.
        appleTarget.resources.copiedFolders = folderReferences.sorted().map {
            AppleTarget.File(key: ($0 as NSString).lastPathComponent, path: "\(projectFolder)/\($0)")
        } + wholeFolders
        // Core Data models, each with the current version the project names (B-77 item 4).
        appleTarget.resources.dataModels = Array(Set(dataModels)).sorted().map {
            AppleTarget.DataModel(path: "\(projectFolder)/\($0)", currentVersion: project.dataModelCurrentVersions[$0])
        }
        if let infoPlist = settings["INFOPLIST_FILE"], !infoPlist.isEmpty {
            appleTarget.infoPlistFile = "\(projectFolder)/\(infoPlist)"
        }

        // ── copy-files phases (B-77) ─────────────────────────────────────────
        // What a synchronized folder's exception set puts into one of the target's
        // copy-files phases, copied there as well as wherever its own type puts it: a file
        // under its name, a folder whole. A destination outside the bundle — the products
        // folder, an absolute path — is not the bundle's, and said so.
        appleTarget.phaseCopies = target.phaseCopies.map { copy in
            let folderPath = "\(projectFolder)/\(copy.folder)"
            guard let destination = layout.folder(forCopyDestination: copy.destination) else {
                return .outside(note: "\(copy.folder)/\(copy.path) is copied by a phase to dstSubfolderSpec \(copy.destination.subfolderSpec), "
                                      + "outside the bundle, which this formula does not write (B-77).")
            }
            let name = (copy.path as NSString).lastPathComponent
            let source = "\(folderPath)/\(copy.path)"
            guard (listing(folderPath) ?? FolderListing()).folders.contains(copy.path) else {
                return .file(destination: destination, name: name, source: source)
            }
            return .folder(destination: destination, name: name, source: source)
        }
        appleTarget.scriptPhases = target.scriptPhases
        return appleTarget
    }

    /// The frameworks of the project's tree a target is built against, relative to the
    /// project's folder: the ones its frameworks phase links, and the ones a framework
    /// search path of the project finds, directly in a folder it names, that the phase does
    /// not — each by name once, the phase's first.
    func projectFrameworks(of target: XcodeProject.Target, settings: XcodeBuildSettings,
                           listing: (String) -> FolderListing?) -> (linked: [String], searched: [String]) {
        let linked = target.linkedFiles.frameworks
        var names = Set(linked.map { ($0 as NSString).lastPathComponent })
        var searched: [String] = []
        for entry in XcodeSearchPaths(settings: settings).frameworkSearchPaths {
            let folderPath = entry.path.isEmpty ? build.projectFolder : "\(build.projectFolder)/\(entry.path)"
            for folder in (listing(folderPath)?.folders ?? []).sorted()
            where !folder.contains("/") && (folder as NSString).pathExtension == "framework" && names.insert(folder).inserted {
                searched.append(entry.path.isEmpty ? folder : "\(entry.path)/\(folder)")
            }
        }
        return (linked, searched)
    }

    /// `ConfigMerger(base: ['settings': ConfigFilter(...)], override: ['literals':
    /// SettingsLiteral(<literals>).output]).output`: the namespace's block of the project's
    /// `semel.config` laid over the machine's `semel.machine.config`, both beside the root
    /// (B-109), with the target's own values laid over that (B-120) — the same shape the

    /// The target's C-family sources — in its synchronized folders less their exceptions,
    /// borrowed from another folder, or listed — and its headers, from what the converter
    /// walked, with the settings they build under. Clang's settings follow Xcode's:
    /// `CLANG_ENABLE_OBJC_ARC` and `CLANG_ENABLE_MODULES` (off unless set, as in Xcode),
    /// the language standards when the project states them, `GCC_PREPROCESSOR_DEFINITIONS`,
    /// `OTHER_CFLAGS` as `arguments`, and the target's triple, as the Swift compiler gets
    /// it; a source's own flags (`additionalCompilerFlagsByRelativePath`) after the
    /// target's. A Swift source's own flags reach nothing, as in Xcode 26.6: a probe's
    /// `-DPROBE_SWIFT_FILE_FLAG` on one Swift file was on no `swiftc` command line (B-77).
    ///
    /// ISSUE: a definition or a flag holding a comma splits in two, and one holding a
    /// quote ends the formula's string — the limit a package's `.define` has. A C++ source
    /// takes `OTHER_CFLAGS` too, where Xcode gives it `OTHER_CPLUSPLUSFLAGS` (by default the
    /// same).
    func objectiveCSources(of target: XcodeProject.Target,
                           identity: TargetIdentity,
                           in sourceFolders: [(XcodeProject.SynchronizedFolder, String)],
                           settings: XcodeBuildSettings,
                           listing: (String) -> FolderListing?,
                           listed: [String],
                           lex: [String] = []) -> AppleTargetEmitter.ObjectiveCSources {
        var result = AppleTargetEmitter.ObjectiveCSources()
        var sources = Set<String>()
        var searchedFolders = Set<String>()
        var headersByKey: [String: String] = [:]
        var lexDescriptions = lex
        for (folder, folderPath) in sourceFolders {
            searchedFolders.insert(folderPath)
            for file in (listing(folderPath) ?? FolderListing()).files where !folder.excludes(file) && !AppleFileRules.isInsideCatalog(file) {
                if AppleFileRules.isLexSource(file) {
                    lexDescriptions.append("\(folder.path)/\(file)")
                }
                if AppleFileRules.isCFamilySource(file) {
                    sources.insert("\(folderPath)/\(file)")
                    if let flags = folder.compilerFlags[file] {
                        result.fileFlags["\(folderPath)/\(file)"] = XcodeBuildSettings.words(flags)
                    }
                }
                if AppleFileRules.isHeader(file) {
                    headersByKey["\(folder.path)/\(file)"] = "\(folderPath)/\(file)"
                }
            }
        }
        // Every header the project references, whichever target it is in, as Xcode's
        // project header map holds them: a listed source finds `"SPConstants.h"` in another
        // group's folder by name, which no folder of its own holds (B-77 item 4). They are
        // its header map rather than its folders: a listed source's own folder is no search
        // path, so a preprocess places the headers and not every source beside them.
        // ISSUE: a header beside a listed source that the project does not reference is not
        // placed, where Xcode finds it beside the includer.
        for header in project.headerPaths where headersByKey[header] == nil {
            headersByKey[header] = "\(build.projectFolder)/\(header)"
        }
        let borrowedFlags = target.borrowedCompilerFlags.merging(target.listedCompilerFlags) { borrowed, _ in borrowed }
        for relativePath in listed + target.borrowedFiles.filter(AppleFileRules.isCFamilySource) {
            let path = "\(build.projectFolder)/\(relativePath)"
            sources.insert(path)
            if let flags = borrowedFlags[relativePath] {
                result.fileFlags[path] = XcodeBuildSettings.words(flags)
            }
        }
        result.headers = headersByKey.keys.sorted().compactMap { key in headersByKey[key].map { (key: key, path: $0) } }

        // The header search paths that name folders of the project, a recursive one with
        // every folder below it. `USER_HEADER_SEARCH_PATHS` is an `-I` like the others.
        // ISSUE: Xcode searches it for a quoted include alone unless `ALWAYS_SEARCH_USER_PATHS
        // = YES`, so an angle include finds a header there that Xcode would not; and the
        // folders are searched in path order, where Xcode searches them in the setting's.
        let searchPaths = XcodeSearchPaths(settings: settings)
        for entry in searchPaths.headerSearchPaths + searchPaths.userHeaderSearchPaths {
            let entryPath = entry.path.isEmpty ? build.projectFolder : "\(build.projectFolder)/\(entry.path)"
            for folder in XcodeSearchPaths.expanded(entry, listing: listing(entryPath)) {
                searchedFolders.insert(folder.isEmpty ? build.projectFolder : "\(build.projectFolder)/\(folder)")
            }
        }
        result.searchPathsOutside = searchPaths.outside
        if let prefixHeader = settings["GCC_PREFIX_HEADER"].map(AppleTargetEmitter.projectRelativePath), !prefixHeader.isEmpty {
            if prefixHeader.hasPrefix("/") || prefixHeader.contains("$(") {
                result.searchPathsOutside.append(prefixHeader)
            } else {
                result.prefixHeader = "\(build.projectFolder)/\(prefixHeader)"
            }
        }
        result.bridgingHeader = settings["SWIFT_OBJC_BRIDGING_HEADER"].map(AppleTargetEmitter.projectRelativePath).flatMap { $0.isEmpty ? nil : $0 }
        result.defines = settings.list("GCC_PREPROCESSOR_DEFINITIONS")
        result.otherFlags = settings.list("OTHER_CFLAGS")
        result.generatedSources = Array(Set(lexDescriptions)).sorted().compactMap { description in
            AppleFileRules.lexGeneratedPath(of: description).map { (path: "\(build.projectFolder)/\($0)",
                                                           description: "\(build.projectFolder)/\(description)") }
        }
        guard !sources.isEmpty || !result.generatedSources.isEmpty else {
            return result
        }
        result.sources = sources.sorted()
        result.headerFolders = searchedFolders.sorted()
        result.compilesCxx = (result.sources + result.generatedSources.map(\.path)).contains {
            AppleFileRules.cxxSourceExtensions.contains(($0 as NSString).pathExtension.lowercased())
        }

        var literals = ["target": identity.target]
        if settings["CLANG_ENABLE_OBJC_ARC"] == "YES" {
            literals["objectiveCARC"] = "true"
        }
        if settings["CLANG_ENABLE_MODULES"] == "YES" {
            literals["modules"] = "true"
        }
        if let standard = settings["GCC_C_LANGUAGE_STANDARD"], !standard.isEmpty, standard != "compiler-default" {
            literals["cStandard"] = standard
        }
        if let standard = settings["CLANG_CXX_LANGUAGE_STANDARD"], !standard.isEmpty, standard != "compiler-default" {
            literals["cxxStandard"] = standard
        }
        // The configuration's code generation: `GCC_OPTIMIZATION_LEVEL` for the compile and,
        // for the macros it defines, the preprocessing; DWARF for a dSYM. Debug's `0` is left
        // unsaid, the compiler's own default, so a Debug build's compiles stay as they were.
        let level = settings["GCC_OPTIMIZATION_LEVEL"].flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }
        var compileLiterals = literals
        if let level {
            literals["optimisationLevel"] = level
            compileLiterals["optimisationLevel"] = level
        }
        if AppleTargetEmitter.debugSymbols(settings).makesDSYM {
            compileLiterals["debugInformation"] = "true"
        }
        result.compilerLiterals = AppleTargetEmitter.ObjectiveCSources.withArguments(compileLiterals, AppleTargetEmitter.compileStageFlags(result.otherFlags))
        if !result.defines.isEmpty {
            literals["defines"] = result.defines.joined(separator: ",")
        }
        // The header map's other half: each header by name under the product,
        // `<QueryKit/QKQuery.h>`, which the preprocessor lays as links (B-77 item 4).
        if !result.headers.isEmpty {
            literals["headerMapProduct"] = identity.productName
        }
        result.preprocessorLiterals = AppleTargetEmitter.ObjectiveCSources.withArguments(literals, result.otherFlags)
        return result
    }
}
