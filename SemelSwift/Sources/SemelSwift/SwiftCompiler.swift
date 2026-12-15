// SwiftCompiler.swift
// semel
//

import CryptoKit
import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - Configuration

struct SwiftCompilerConfiguration {
    let toolDescriptor: ToolDescriptor
    let arguments: [String]
    let environment: [String: String]
    /// Which SDK, as `xcrun --sdk` names it: `macosx` unless declared, `iphonesimulator`
    /// for an iOS package. The path handed to `-sdk`, the `sdkVersion` check and the SDK
    /// fingerprint in the cache key all follow it.
    let sdk: String
    /// The `-target` triple (`arm64-apple-ios18.0-simulator`); nil passes none, which is
    /// the host, as every tree built before this setting existed.
    let target: String?
    /// Declared in semel.config; nil means whatever this machine has.
    let sdkVersion: String?
    /// Declared in semel.config; nil means no -O flag at all.
    /// Compiler-only: the linker takes no optimisation flag, so this key lives under
    /// `swift.compiler` and the linker's selector never sees it.
    let optimisationLevel: String?
    /// `debugInformation=true`: DWARF in each object, `-g`, for a dSYM made from the link,
    /// as an Xcode configuration whose `DEBUG_INFORMATION_FORMAT` is `dwarf-with-dsym` asks.
    /// Its paths are the input file system's and `/semel` for the sandbox
    /// (`-file-compilation-dir`), and it names no imported Clang module's cache file, so a
    /// compile gives the same bytes every run and on every machine. Off unless stated.
    let debugInformation: Bool
    let moduleName: String
    let parseAsLibrary: Bool
    /// The target's `.swiftLanguageMode`, carried by the converter as a literal; nil means
    /// the compiler's default mode, which is what every target without one built with.
    let languageMode: String?
    /// The target's `.enableUpcomingFeature` and `.enableExperimentalFeature` names, each an
    /// `-enable-upcoming-feature` or `-enable-experimental-feature` (B-77). Literals from the
    /// converter, as `languageMode` is.
    let upcomingFeatures: [String]
    let experimentalFeatures: [String]
    /// The target's `.defaultIsolation`, `MainActor` or `nonisolated`, a
    /// `-default-isolation` as SwiftPM passes it: a target that declares `MainActor`
    /// compiles only with it, its declarations calling one another as the main actor's.
    /// Nil passes nothing, swiftc's own `nonisolated`.
    let defaultIsolation: String?
    /// The target's Swift `.define` names, each a `-D`.
    let defines: [String]
    /// The package a package target belongs to, `-package-name`, which SwiftPM passes to
    /// every target so that `package` declarations are visible across the package's
    /// targets (SE-0386): CodeEditTextView's `package(set) public var textStorage` does
    /// not compile without one. A literal from the converter; nil for an app's target.
    let packageName: String?
    /// The target's `.unsafeFlags`, passed as they stand after everything else the
    /// settings give, as SwiftPM places them. A JSON list in the setting, since a flag may
    /// hold the comma every other list here is joined with.
    let unsafeFlags: [String]
    /// SPM's `sources:` list, relative to the target folder. Empty means the whole tree.
    let sourcePaths: [String]
    /// SPM's `exclude:` list, relative to the target folder.
    let excludedPaths: [String]
    /// The bundle the target's resources are built into, `FoodTruckKit_FoodTruckKit`, when
    /// it has any (B-77). Set, the compiler adds the source SwiftPM would generate: the
    /// `Bundle.module` accessor that finds that bundle at run time. A formula literal from
    /// the converter, so it is part of the node's identity and of its key.
    let resourceBundleName: String?
    /// `SWIFT_OBJC_INTERFACE_HEADER_NAME`, `sequel-ace-Swift.h` (B-77 item 4): set, the
    /// compiler writes the Objective-C interface of the module's `@objc` declarations under
    /// that name, which the target's Objective-C imports; a literal from the converter.
    let objectiveCHeaderName: String?
    /// `importsUnderlyingModule=true`: the module's own Objective-C, the clang module of the
    /// same name a framework on `frameworkTrees` declares, is imported into its Swift, as
    /// Xcode compiles a framework target's Swift beside its Objective-C — SPMySQL's
    /// `SAProxyReconnectCoordinator` names `SPMySQLConnectionProxy` (B-77 item 4).
    let importsUnderlyingModule: Bool
    /// `compilationMode`: `wholeModule`, the default, one `-whole-module-optimization`
    /// compile on one core writing one object; or `batch`, the module's files compiled by
    /// `batchJobs` frontends at once, one object each, as Xcode compiles a Debug build. A
    /// project's choice in its config: the objects are the same code either way. On a
    /// 10-core Mac a one-line edit to an iOS app rebuilt in 48 s where it took 80 (B-172).
    let isBatch: Bool
    /// `batchJobs`: how many frontends a batch compile runs at once; 8 when not stated. A
    /// number on the command line, so a fixed one, not this machine's cores.
    let batchJobs: Int
    /// `incremental=true`, opt-in: a batch compile that starts from the state its last run
    /// left — the driver's dependency records and the objects — and compiles only the files
    /// that changed and those that depend on them, as Xcode does. The state is the node's
    /// carried state, a value in the graph, never a folder of the machine's (B-172). It is
    /// used only when everything but the sources is as it was (`IncrementalState`), and a
    /// run that used it is never cached.
    let incremental: Bool
    /// `incrementalCleanEvery`: after this many runs from a state, the next is clean, so a
    /// wrong object an incremental run kept lives no longer than that; 20 when not stated.
    let incrementalCleanEvery: Int
    /// `emitsModule=false`: no `.swiftmodule`, for a target nothing imports — an application,
    /// an extension — whose module the driver would type-check the whole of on one core to
    /// write (B-172). A literal from the converter; true when not stated.
    let emitsModule: Bool
    /// `findsTestingModules=true`: the platform's testing modules on the search paths, as
    /// Xcode gives them to a test bundle's target, which imports XCTest (B-172). A literal
    /// from the converter. A package's target finds them without it.
    let findsTestingModules: Bool
    /// `callGraph=true`, opt-in: a typecheck beside the compile writes an index store, and
    /// the node reads it into the module's `SwiftCallGraph` on `callGraph`, what the test
    /// walk reads to decide which test classes may be nodes (B-172). A formula literal, as
    /// the converter's literals for a test bundle's targets are, or
    /// `swift.compiler.callGraph=true` in a project's config for every compile. The compile
    /// itself is the same either way (`SwiftCompilerCallGraph`).
    let callGraph: Bool
    /// `explicitModules=true`: the clang modules the module's Swift imports are each built
    /// once, by a node of their own, in the Swift importer's context, and handed to the
    /// compile as `.pcm` files (#276, milestone 3). A project setting, as
    /// `clang.preprocessor.explicitModules` is for its Objective-C; on unless a project's
    /// config says `explicitModules=false` (`isExplicit(configuration:)`).
    let explicitModules: Bool
    /// The machine file's fingerprint of the SDK (B-47): a builder of a clang module is told
    /// it, so a changed SDK makes a new builder rather than waking an old one.
    let sdkFingerprint: String?

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        moduleName = required.value("moduleName")
        try required.check()

        // Extra flags a formula states about the target — `-D DEBUG`,
        // `-application-extension` — comma-joined like every list in a setting. A
        // formula literal, so a config file cannot change what the target is.
        arguments = Self.pathList(properties["arguments"])
        environment = [:]
        sdk = properties["sdk"] ?? defaultSDKName
        target = properties["target"]
        sdkVersion = properties["sdkVersion"]
        optimisationLevel = properties["optimisationLevel"]
        parseAsLibrary = properties["parseAsLibrary"] != "false"
        languageMode = properties["languageMode"]
        upcomingFeatures = Self.pathList(properties["upcomingFeatures"])
        experimentalFeatures = Self.pathList(properties["experimentalFeatures"])
        defaultIsolation = properties["defaultIsolation"].flatMap { $0.isEmpty ? nil : $0 }
        defines = Self.pathList(properties["defines"])
        packageName = properties["packageName"].flatMap { $0.isEmpty ? nil : $0 }
        unsafeFlags = try Self.flagList(properties["unsafeFlags"])
        sourcePaths = Self.relativePathList(properties["sourcePaths"])
        excludedPaths = Self.relativePathList(properties["excludedPaths"])
        resourceBundleName = properties["resourceBundleName"].flatMap { $0.isEmpty ? nil : $0 }
        objectiveCHeaderName = properties["objectiveCHeaderName"].flatMap { $0.isEmpty ? nil : $0 }
        importsUnderlyingModule = properties["importsUnderlyingModule"] == "true"
        // An incremental compile is a batch one: the driver keeps a record per file.
        incremental = properties["incremental"] == "true"
        switch properties["compilationMode"] ?? "wholeModule" {
        case "wholeModule": isBatch = incremental
        case "batch":       isBatch = true
        case let other:
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).compilationMode", value: other,
                                                    accepted: ["wholeModule", "batch"])
        }
        guard let jobs = Int(properties["batchJobs"] ?? "8"), jobs > 0 else {
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).batchJobs", value: properties["batchJobs"] ?? "",
                                                    accepted: ["a positive number"])
        }
        batchJobs = jobs
        guard let cleanEvery = Int(properties["incrementalCleanEvery"] ?? "20"), cleanEvery > 0 else {
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).incrementalCleanEvery",
                                                    value: properties["incrementalCleanEvery"] ?? "", accepted: ["a positive number"])
        }
        incrementalCleanEvery = cleanEvery
        emitsModule = properties["emitsModule"] != "false"
        findsTestingModules = properties["findsTestingModules"] == "true"
        callGraph = properties[Self.callGraphKey] == "true"
        debugInformation = properties["debugInformation"] == "true"
        switch properties[Self.explicitModulesKey] ?? "true" {
        case "true":  explicitModules = true
        case "false": explicitModules = false
        case let other:
            throw ErrorCondition.settingNotAccepted(key: "\(Self.settingNamespace).explicitModules", value: other,
                                                    accepted: ["true", "false"])
        }
        sdkFingerprint = properties[sdkFingerprintMachineSettingKey]
    }

    /// The setting that asks for the call graph; the cache key reads it too.
    static let callGraphKey = "callGraph"

    /// The setting that turns explicit clang modules off; the cache key reads it too.
    static let explicitModulesKey = "explicitModules"

    /// Whether a configuration's clang modules are explicit, as `explicitModules` is read:
    /// unless it says `false`. A value neither `true` nor `false` fails in `init`, where
    /// the configuration is read whole; the key, read before that, takes it as on.
    static func isExplicit(configuration properties: [String: String]) -> Bool {
        properties[explicitModulesKey] != "false"
    }

    /// The source SwiftPM generates for a target with resources, as this build lays the
    /// bundle out: beside the executable in an iOS bundle, under `Contents/Resources` in
    /// a macOS one, or beside the code that asks, for a test or a tool run in place.
    /// Looked up at first use and kept, as SwiftPM's is.
    static func resourceBundleAccessorSource(bundleName: String) -> String {
        """
        import Foundation

        private final class SemelResourceBundleFinder {}

        extension Foundation.Bundle {
            /// The resource bundle of this module, `\(bundleName).bundle`.
            static let module: Bundle = {
                let bundleName = "\(bundleName).bundle"
                let candidates = [
                    Bundle.main.bundleURL,
                    Bundle.main.bundleURL.appendingPathComponent("Contents/Resources"),
                    Bundle(for: SemelResourceBundleFinder.self).bundleURL,
                ]
                for candidate in candidates {
                    let path = candidate.appendingPathComponent(bundleName).path
                    if let bundle = Bundle(path: path) {
                        return bundle
                    }
                }
                fatalError("unable to find bundle named \\(bundleName)")
            }()
        }

        """
    }

    /// The name the accessor is placed under among the sources.
    static let resourceBundleAccessorFileName = "resource_bundle_accessor.swift"

    /// Configuration values are one line of `key=value`, so a list is comma-joined.
    private static func pathList(_ value: String?) -> [String] {
        (value ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    /// A list of paths relative to the target's folder, each as a manifest may write it —
    /// `Crashlytics/Rollouts/`, `./Sources` — taken as the walk spells paths, with no `.`
    /// segment and no slash behind, which is how SwiftPM reads it: Firebase's
    /// `FirebaseCrashlyticsSwift` lists its one folder with the slash, and compiled nothing
    /// (B-77 item 4).
    static func relativePathList(_ value: String?) -> [String] {
        pathList(value)
            .map { $0.split(separator: "/").filter { $0 != "." }.joined(separator: "/") }
            .filter { !$0.isEmpty }
    }

    /// `unsafeFlags` as the converter writes it: a JSON list of strings, on one line.
    static func encodedFlagList(_ flags: [String]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(flags), as: UTF8.self)
    }

    private static func flagList(_ value: String?) throws -> [String] {
        guard let value, !value.isEmpty else {
            return []
        }
        guard let flags = try? JSONDecoder().decode([String].self, from: Data(value.utf8)) else {
            throw ErrorCondition.settingNotAList(key: "\(settingNamespace).unsafeFlags", value: value)
        }
        return flags
    }

    /// Where this node's settings live in a config file: `swift.compiler.sdkVersion`.
    static let settingNamespace = derivedSettingNamespace(forTypeName: "SwiftCompiler")
}

// MARK: - Source scope

/// Which files under a target's folder actually belong to the target.
///
/// SPM lets a target declare an explicit `sources:` list, and lets one target's directory
/// contain another's — this repository's own executable target is `semel`, whose
/// directory also holds SemelCLI's sources and the XCTest target. So "every .swift
/// file beneath the folder" is not the same thing as "this target's sources", and the
/// recursive walk needs both predicates to stay honest.
struct SourceScope {
    static let documentationCatalogExtension = "docc"

    let roots: [String]
    let sourcePaths: [String]
    let excludedPaths: [String]

    /// A file belongs to the target when it sits under one of the listed source paths
    /// (or none were listed) and under none of the excluded ones.
    func includesFile(_ fullPath: String) -> Bool {
        guard let relative = relativePath(of: fullPath) else {
            return sourcePaths.isEmpty
        }

        guard !isExcluded(relative) else {
            return false
        }

        return sourcePaths.isEmpty || sourcePaths.contains { Self.isAtOrUnder(relative, $0) }
    }

    /// A folder is worth walking when it is under a listed source path *or* an ancestor
    /// of one — `sources: ["Core/Thing.swift"]` still has to descend through `Core`.
    /// Never a documentation catalog: SwiftPM and Xcode take a `.docc` folder as one
    /// item for `docc`, and the Swift a tutorial keeps in it — SwiftTreeSitter's
    /// `Documentation.docc/Code/…package.swift`, which imports `PackageDescription` — is
    /// not the target's.
    func includesFolder(_ fullPath: String) -> Bool {
        guard (fullPath as NSString).pathExtension.lowercased() != Self.documentationCatalogExtension else {
            return false
        }
        guard let relative = relativePath(of: fullPath) else {
            return sourcePaths.isEmpty
        }

        guard !isExcluded(relative) else {
            return false
        }

        return sourcePaths.isEmpty || sourcePaths.contains {
            Self.isAtOrUnder(relative, $0) || Self.isAtOrUnder($0, relative)
        }
    }

    private func isExcluded(_ relative: String) -> Bool {
        excludedPaths.contains { Self.isAtOrUnder(relative, $0) }
    }

    /// Path beneath whichever target root contains `fullPath`, or nil if none does.
    private func relativePath(of fullPath: String) -> String? {
        for root in roots where fullPath.hasPrefix(root + "/") {
            return String(fullPath.dropFirst(root.count + 1))
        }
        return nil
    }

    /// True when `path` is `prefix` itself or sits inside it. Compared segment-wise so
    /// "CoreExtras" is not mistaken for something under "Core".
    private static func isAtOrUnder(_ path: String, _ prefix: String) -> Bool {
        path == prefix || path.hasPrefix(prefix + "/")
    }
}

// MARK: - Node

struct SwiftCompiler: Node {
    public static let kind: UInt = 20

    /// At 2, no module interface and no `swiftinterface` port: a package target's
    /// `-warnings-as-errors` made swiftc's warning that an interface wants library evolution
    /// fatal (B-77). At 3, the folder's tree is asked for on `inputFolderTrees`, where its
    /// subfolders were walked on `inputSubfolders` a level per run (B-135). At 4, a
    /// `.docc` folder is not walked for sources, and `packageName` is `-package-name`
    /// (B-77). At 5, several wires on a one-wire port are an error naming them, where one
    /// configuration was compiled with (B-141).
    /// 6: a failure is published as an `ErrorDocument`, the typed value a client renders,
    /// where it was a sentence (B-145).
    /// 7: a source removed from the target's folder is let go of by the walk, which
    /// publishes its demands without it, where the removed file stopped the run before the
    /// walk and the compile held it for good (B-149).
    /// 8: `objectiveCHeaderName` writes the module's Objective-C interface, published on the
    /// new `objectiveCHeader` port (B-77 item 4).
    /// 9: a listed or excluded path with a slash behind or a `.` segment is the folder it
    /// names, where it named nothing (B-77 item 4).
    /// 10: a package's target compiled for the Mac finds the platform's testing modules,
    /// XCTest and Testing, on the search paths `swift build` gives it (B-80).
    /// 11: the implicit module cache is a folder of the sandbox, `-module-cache-path`, where
    /// swiftc kept it in the user's cache folder (B-157). The bytes it writes are the same;
    /// the command line is not.
    /// 12: the objects are also published as a tree, `objects`; `compilationMode=batch`
    /// compiles the module's files in parallel, one object each (B-172).
    /// 13: `incremental=true` compiles from the state its last run carried, on the new
    /// `incrementalState` port, and says such a run is not reproducible (B-172).
    /// 14: the state records what its fingerprint was taken over, and a run that does not use
    /// a state says why in its log (B-172).
    /// 15: an incremental compile keeps its frontends' partial modules and its module in its
    /// state, reads through a path that is the same on every run, and `emitsModule=false`
    /// writes no module (B-172).
    /// 17: a state is taken only from this version, and a run from one that throws runs again
    /// clean; past what 15 and 16 recorded while 15 still merged its module from partial
    /// modules, which wrote none.
    /// 18: a package's target finds the testing modules on every platform, where only on
    /// the Mac, and `findsTestingModules=true` gives them to a test bundle's (B-172).
    /// 19: the SDK's own testing frameworks among them, where StoreKitTest is on iOS.
    /// 20: a state is used when an imported Swift module differs from the one it was made
    /// with, its fingerprint taking modules by their paths, and the module is laid as new.
    /// 21: the new `callGraph` port, the module's `SwiftCallGraph` when `callGraph=true`
    /// and the empty file otherwise (B-172).
    /// 22: the graph names the modules of its externals the SDK or the toolchain provides
    /// (`SwiftCallGraph.sdkModules`, the test-leaves design, step 4).
    /// 23: with `explicitModules`, the module is scanned, the clang modules it reaches are
    /// built by nodes of their own on the new dynamic ports `moduleScan` and
    /// `precompiledModules`, and the compile loads their `.pcm` files (#276, milestone 3).
    /// 24: an explicit compile keys on the toolchain's prebuilt modules.
    /// 25: a configuration that does not state `explicitModules` compiles with explicit
    /// clang modules; `explicitModules=false` turns them off (#276, milestone 4).
    public static let implementationVersion = 25

    /// The implicit module cache, a folder of the sandbox, as clang's is
    /// (`ClangLanguageFeatures.moduleCachePath`): the Clang modules and the SDK's modules a
    /// compile builds are derived from the SDK and the inputs, so they live and die with the
    /// run and are never an output. Without it swiftc keeps them in the user's cache
    /// folder, which `HOME` and `TMPDIR` do not move — a writable folder every compile
    /// reads, outside the sandbox, that only grows. Relative, like every path on the command
    /// line. The compiler validates what the cache holds, so where it is changes no byte of
    /// the object or the module: the module serializes no debugging options, and nothing
    /// here asks for debug information.
    /// ISSUE: a `-g` a target's own flags add records each module it imported at the `.pcm`'s
    /// absolute path, which names the sandbox; in the user's cache folder it named a folder
    /// of this machine instead.
    static let moduleCachePath = "\(ToolSandbox.derivedStateFolderName)/swift-module-cache"

    // MARK: Ports

    static let configuration         = "configuration"
    static let inputSourceFiles      = "sourceFiles"          // dynamic: one wire per .swift file
    /// Source files a formula names one by one, beside the folder's — what a target takes
    /// from another target's folder. Placed in the sandbox under `extra/` by wire key.
    static let inputExtraSourceFiles = "extraSourceFiles"
    static let inputFolder           = "inputFolder"          // manifest to watch for swift files
    /// Dynamic port — the subtree manifest of each folder on `inputFolder`, keyed by that
    /// folder's path (B-135). A manifest lists only a folder's own children; the tree lists
    /// every folder below, so a nested source tree is known on the pass after the first,
    /// however deep, and its files are asked for then, where a walk asked for one more level
    /// of subfolders per run.
    static let inputFolderTrees      = "inputFolderTrees"
    static let inputModules          = "inputModules"         // one wire per upstream swiftmodule
    /// Trees of `.swiftmodule` files, one wire each — what a package's `modules_P()`
    /// carries: every module behind a product, decided by the package's converter, made
    /// importable by a formula that only knows the product's name. The trees are merged
    /// into one `modules` folder on the import path; two products sharing a target share
    /// its module.
    static let inputModuleTrees      = "moduleTrees"
    /// Trees of frameworks, one wire each — what a package's `frameworks_P()` carries: the
    /// slice of every binary target behind a product, each under its own name
    /// (`Sparkle.framework/…`), as `XCFrameworkSliceSelector` chose it (B-77). Merged into
    /// one `frameworks` folder and put on the framework search path, so `import Sparkle`
    /// finds `Sparkle.framework/Modules`.
    static let inputFrameworkTrees   = "frameworkTrees"
    /// Folder manifests for system-library targets (e.g. GRDBSQLite).
    /// Each entry key becomes the subdirectory name placed in the sandbox.
    static let inputModuleMapFolders = "inputModuleMapFolders"
    /// Dynamic port — actual file content wired from StaticFile nodes discovered
    /// via inputModuleMapFolders.  Wire key format: "<dirName>/<filename>".
    static let inputModuleMapFiles   = "inputModuleMapFiles"
    /// The sandbox folder the framework trees are merged into, and the `-F` it takes.
    static let frameworksFolder      = "frameworks"
    /// An application target's Objective-C bridging header (B-77): one wire, keyed by its
    /// path relative to the project — `Mac/NetNewsWire-Bridging-Header.h` — placed under
    /// `objc/` at that path and handed to `-import-objc-header`, so the target's Swift sees
    /// what it declares.
    static let bridgingHeader        = "bridgingHeader"
    /// Trees of the headers a bridging header may import, keyed by path relative to the
    /// project as the header is — the target's own headers, `headers_<Target>()` — merged
    /// under `objc/` beside it. Each folder holding one is a search path for the importer,
    /// which is what Xcode's header map gives a target: a quoted import finds a header of
    /// the target by name wherever in its folders the header sits.
    static let headerTrees           = "headerTrees"
    /// The folder the bridging header and the header trees are placed under.
    static let objectiveCFolder      = "objc"
    /// Trees each placed under its wire's key with no search path of their own: what a
    /// module map on `inputModuleMapFolders` names by a path relative to itself — SPMySQL's
    /// `MySQLClient` map, `header "../../MySQL Client Libraries/include/mysql.h"` — laid where
    /// that path reaches (B-77 item 4).
    static let includeTrees          = "includeTrees"
    /// The executables of the package macros the target uses, one wire each keyed by the
    /// macro's module name, as `SwiftFormulaConverter` links them (B-80). Each is placed
    /// under `macros/` at its key and handed to `-load-plugin-executable` as
    /// `macros/<Module>#<Module>`, which is how SwiftPM gives a target its macros: the
    /// compiler launches the executable and asks it to expand what the module declares.
    /// An input like any other, so a changed macro moves the key of every compile that
    /// loads it and of nothing else. Never `-external-plugin-path`, which searches a folder
    /// by name for a library the toolchain's plugin server loads.
    static let macroExecutables      = "macroExecutables"
    /// The sandbox folder the macro executables are placed in.
    static let macrosFolder          = "macros"
    static let outputObject          = "object"
    /// The module's objects as a tree: the one object of a whole-module compile under its
    /// name, or one per source file of a batch compile. What the converters wire to a
    /// linker's `objectTrees`; `object` is the whole-module compile's alone, and the empty
    /// file in a batch compile.
    static let outputObjects         = "objects"
    /// Where a batch compile writes its objects, and the map that tells swiftc so.
    static let objectsFolder         = "objects"
    static let outputFileMapName     = "output-file-map.json"
    /// The state an incremental compile carries to its next run, which the engine hands
    /// back as `previousState` (`SwiftIncrementalState`); `initializing` when there is none.
    static let outputIncrementalState = "incrementalState"
    static let outputModule          = "swiftmodule"
    /// The Objective-C interface `objectiveCHeaderName` asks for — what Xcode writes as
    /// `<Module>-Swift.h` for a target's Objective-C to import (B-77 item 4) — and the empty
    /// file when the configuration asks for none.
    static let outputObjectiveCHeader = "objectiveCHeader"
    /// What the module's code calls, as a `SwiftCallGraph`, when `callGraph=true` asks for
    /// it (B-172), and the empty file when the configuration does not.
    static let outputCallGraph       = "callGraph"
    /// Where the indexing run of a compile asked for its call graph writes the index store.
    /// Read by the node and never published: the store names the sandbox and the time it
    /// was written.
    static let indexStoreFolder      = "index-store"
    static let infoLog               = "infoLog"
    /// With `explicitModules`, the module's scan (`SwiftModuleScanner`), one wire (#276).
    static let moduleScan            = "moduleScan"
    /// The one wire on `moduleScan`.
    static let moduleScanWire        = "scan"
    /// With `explicitModules`, the closure of each module the scan names that no other one
    /// imports, by the module's name: every module the scan names, once merged.
    static let precompiledModules    = "precompiledModules"
    /// The static ports a scan reads, by the same names on the scanner: everything the
    /// compile places but the sources and the module maps its walks found, which the scanner
    /// is given as the files the compile demanded. Not `inputFolder` or
    /// `inputModuleMapFolders`, which say only which files those are.
    static let portsAScanReads = [configuration, inputExtraSourceFiles, inputModules, inputModuleTrees, inputFrameworkTrees,
                                  bridgingHeader, headerTrees, includeTrees, macroExecutables]

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [
            .required(configuration),
            // Optional: a target that borrows every source it has, as an extension can,
            // has no folder of its own.
            .optional(inputFolder, .many),
            .optional(inputExtraSourceFiles, .many),
            .optional(inputModules, .many),
            .optional(inputModuleTrees, .many),
            .optional(inputFrameworkTrees, .many),
            .optional(inputModuleMapFolders, .many),
            .optional(bridgingHeader),
            .optional(headerTrees, .many),
            .optional(includeTrees, .many),
            .optional(macroExecutables, .many),
            .dynamic(inputSourceFiles),
            .dynamic(inputFolderTrees),
            .dynamic(inputModuleMapFiles),
            .dynamic(moduleScan),
            .dynamic(precompiledModules),
        ],
        outputPorts: [outputObject, outputObjects, outputModule, outputObjectiveCHeader, outputCallGraph, infoLog,
                      outputIncrementalState],
        carriedStatePort: outputIncrementalState
    )

    // The SDK a build declares reaches this node the ordinary way: `swift.compiler.sdkVersion`
    // in a `semel.config` inside the input file system, wired in like anything else, so
    // changing it reschedules what depends on it. What is *linked against* still does not —
    // `-sdk` is resolved with `xcrun` at run time, and the SDK's own contents are never an
    // input at all. A declared version is checked against the machine rather than describing
    // it. See B-47.

    // MARK: - Inputs / Outputs

    struct SwiftCompilerInputs {
        let configuration: SwiftCompilerConfiguration
        let sourceFiles: [FileNameAndContent]
        let moduleFiles: [FileNameAndContent]
        /// Every file of every module tree, placed under its wire's key.
        let moduleTreeFiles: [FileNameAndContent]
        /// Every file of every framework tree, merged under `frameworks`.
        let frameworkTreeFiles: [FileNameAndContent]
        let moduleMapFiles: [FileNameAndContent]
        /// The bridging header, under `objc/`, when one is wired.
        let bridgingHeader: FileNameAndContent?
        /// Every file of every header tree, under `objc/`, less the bridging header itself.
        let objectiveCHeaderFiles: [FileNameAndContent]
        /// Every file of every include tree, each tree under its wire's key.
        let includeTreeFiles: [FileNameAndContent]
        /// Each macro executable under `macros/`, laid executable, with the module it
        /// implements, ordered by module.
        let macroExecutables: [(module: String, file: FileNameAndContent)]
        let inputFolderManifests: [(String, FolderManifest)]
        /// The tree of each folder on `inputFolder` that has arrived, keyed by its path.
        let inputFolderTrees: [String: FolderSubtreeManifest]
        let moduleMapFolderManifests: [(String, FolderManifest)]
        /// The names of the wires placed on the dynamic ports so far.
        let wiredSourceFiles: Set<String>
        let wiredFolderTrees: Set<String>
        let wiredModuleMapFiles: Set<String>
        /// The wires on the dynamic file ports whose source has been removed, left out of
        /// `sourceFiles` and `moduleMapFiles`. Read where the others are, a removed file
        /// would stop the run before the walk that lets go of it, and the compile would
        /// demand it for good; left for the walk, it is dropped from the demands, and a
        /// compile that still has one is stopped by it (`compile`).
        let removedFiles: [String]
        /// What the last run carried, and the configuration's text, which a state's
        /// fingerprint is taken over (B-172).
        let previousState: NodeValue?
        let configurationText: String
        /// What the node was handed, for the sources of its own wires a demand names
        /// (`ProcessInput.source(ofWire:onPort:)`, #276).
        let processInput: ProcessInput

        /// What has arrived on `moduleScan`, nil when nothing is wired there yet.
        var moduleScanValue: NodeValue? {
            processInput.inputValues[SwiftCompiler.moduleScan]?[SwiftCompiler.moduleScanWire]
        }

        /// What has arrived on `precompiledModules`, by module name.
        var precompiledModuleValues: [String: NodeValue] {
            processInput.inputValues[SwiftCompiler.precompiledModules] ?? [:]
        }

        init(input: ProcessInput) throws {
            processInput = input
            wiredSourceFiles    = Set((input.inputValues[SwiftCompiler.inputSourceFiles] ?? [:]).keys)
            wiredFolderTrees    = Set((input.inputValues[SwiftCompiler.inputFolderTrees] ?? [:]).keys)
            wiredModuleMapFiles = Set((input.inputValues[SwiftCompiler.inputModuleMapFiles] ?? [:]).keys)

            let configString = try input.onlyWire(onRequiredPort: SwiftCompiler.configuration)
                .value.expectValue().resolveAsString()

            configuration = try .init(properties: [String: String](plainText: configString))
            configurationText = configString
            previousState = input.previousState

            var removed: [String] = []
            let discovered = try (input.inputValues[SwiftCompiler.inputSourceFiles] ?? [:])
                .compactMap { fileName, nodeValue -> FileNameAndContent? in
                    if case .noValue(.deleted) = nodeValue {
                        removed.append(fileName)
                        return nil
                    }
                    return FileNameAndContent(filePath: fileName, hash: try nodeValue.expectValue())
                }
            let extra = try (input.inputValues[SwiftCompiler.inputExtraSourceFiles] ?? [:])
                .map { fileName, nodeValue in
                    FileNameAndContent(filePath: "extra/" + fileName, hash: try nodeValue.expectValue())
                }
            // The accessor a target with resources compiles with (B-77): a source of this
            // node's making, interned like a file the walk found.
            var generated: [FileNameAndContent] = []
            if let bundleName = configuration.resourceBundleName {
                let source = SwiftCompilerConfiguration.resourceBundleAccessorSource(bundleName: bundleName)
                generated.append(FileNameAndContent(filePath: SwiftCompilerConfiguration.resourceBundleAccessorFileName,
                                                    hash: try source.intern()))
            }
            sourceFiles = (discovered + extra + generated).sorted { $0.filePath < $1.filePath }

            moduleFiles = try (input.inputValues[SwiftCompiler.inputModules] ?? [:])
                .map { fileName, nodeValue in
                    FileNameAndContent(filePath: fileName + ".swiftmodule", hash: try nodeValue.expectValue())
                }
                .sorted { $0.filePath < $1.filePath }

            moduleTreeFiles = try TreeManifest.mergedInputFiles(in: input, port: SwiftCompiler.inputModuleTrees, under: "modules")
            frameworkTreeFiles = try TreeManifest.mergedInputFiles(in: input, port: SwiftCompiler.inputFrameworkTrees,
                                                                   under: SwiftCompiler.frameworksFolder)

            var bridging: FileNameAndContent?
            if let bridgingWire = try input.onlyWire(onOptionalPort: SwiftCompiler.bridgingHeader) {
                bridging = FileNameAndContent(filePath: (Path(SwiftCompiler.objectiveCFolder) / Path(bridgingWire.key)).string,
                                              hash: try bridgingWire.value.expectValue())
            }
            bridgingHeader = bridging
            objectiveCHeaderFiles = try TreeManifest.mergedInputFiles(in: input, port: SwiftCompiler.headerTrees,
                                                                      under: SwiftCompiler.objectiveCFolder)
                .filter { $0.filePath != bridging?.filePath }
            var includeFiles: [String: FileNameAndContent] = [:]
            for (key, value) in (input.inputValues[SwiftCompiler.includeTrees] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let tree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
                for entry in tree.entries {
                    let file = entry.placed(under: Path(key)).asInputFile
                    if includeFiles[file.filePath] == nil {
                        includeFiles[file.filePath] = file
                    }
                }
            }
            includeTreeFiles = includeFiles.keys.sorted().compactMap { includeFiles[$0] }

            macroExecutables = try (input.inputValues[SwiftCompiler.macroExecutables] ?? [:])
                .sorted { $0.key < $1.key }
                .map { module, nodeValue in
                    (module, FileNameAndContent(filePath: (Path(SwiftCompiler.macrosFolder) / Path(module)).string,
                                                hash: try nodeValue.expectValue(),
                                                mode: FileMetadata.executableMode))
                }

            // Module map files: wire key is already "<dirName>/<filename>".
            moduleMapFiles = try (input.inputValues[SwiftCompiler.inputModuleMapFiles] ?? [:])
                .compactMap { wireKey, nodeValue -> FileNameAndContent? in
                    if case .noValue(.deleted) = nodeValue {
                        removed.append(wireKey)
                        return nil
                    }
                    return FileNameAndContent(filePath: wireKey, hash: try nodeValue.expectValue())
                }
                .sorted { $0.filePath < $1.filePath }
            removedFiles = removed.sorted()

            inputFolderManifests = try SwiftCompiler.decodeFolderManifests(
                input: input, port: SwiftCompiler.inputFolder)

            // Decoded strictly, like inputFolder: a tree that failed to arrive would silently
            // shrink the source set, and a partial whole-module compile fails with baffling
            // "cannot find type" errors far from the cause.
            let trees = FolderTreeWalk.trees(in: input, port: SwiftCompiler.inputFolderTrees)
            for key in wiredFolderTrees.sorted() where trees[key] == nil {
                throw ErrorCondition.valueUnreadable(form: .folderSubtreeManifest, port: SwiftCompiler.inputFolderTrees, wire: key)
            }
            inputFolderTrees = trees

            var allModuleMapFolders = [(String, FolderManifest)]()
            for (key, value) in (input.inputValues[SwiftCompiler.inputModuleMapFolders] ?? [:]).sorted(by: { $0.key < $1.key }) {
                guard let jsonStr = try? value.expectValue().resolveAsString(),
                      let manifest = try? TypeRegistry.decode(encodedJSON: jsonStr) as? FolderManifest
                else { continue }
                allModuleMapFolders.append((key, manifest))
            }
            moduleMapFolderManifests = allModuleMapFolders
        }
    }

    /// Decodes every FolderManifest wired to `port`, ordered by wire key.
    ///
    /// Sorted for the same reason the source file list is sorted: these end up as an
    /// ordered list feeding a command line, and Swift's Dictionary iteration order is
    /// seeded per process, so an unsorted walk would produce a different invocation
    /// on every run.
    private static func decodeFolderManifests(input: ProcessInput, port: String) throws -> [(String, FolderManifest)] {
        var result = [(String, FolderManifest)]()
        for (key, value) in (input.inputValues[port] ?? [:]).sorted(by: { $0.key < $1.key }) {
            let object = try? TypeRegistry.decode(encodedJSON: value.expectValue().resolveAsString())
            guard let folderManifest = object as? FolderManifest else {
                throw ErrorCondition.valueUnreadable(form: .folderManifest, port: port, wire: key)
            }
            result.append((key, folderManifest))
        }
        return result
    }

    struct SwiftCompilerOutputs {
        let outputObject: NodeValue
        let outputModule: NodeValue
        var infoLog:      NodeValue
        let inputSourceFilesSpecs:    [String: GraphSpecNode]
        let inputFolderTreesSpecs:    [String: GraphSpecNode]
        let inputModuleMapFilesSpecs: [String: GraphSpecNode]
        /// Set by a compile that succeeded; otherwise the interface is in the state the
        /// module is — waiting, or failed with it.
        var objectiveCHeader: NodeValue?
        /// Set by a compile that succeeded; otherwise the call graph is in the module's state.
        var callGraph: NodeValue?
        /// Set by a compile that succeeded; otherwise the objects are in the object's state.
        var objects: NodeValue?
        /// The state the next run is handed: a compile's new one, or the one this run was
        /// handed, kept, when it made none.
        var incrementalState: NodeValue = .noValue(reason: .initializing)
        /// False for a run that compiled from a state.
        var reproducible = true
        /// With `explicitModules`, the scan asked for, and the builders of its modules (#276).
        var moduleScanSpecs: [String: GraphSpecNode] = [:]
        var precompiledModulesSpecs: [String: GraphSpecNode] = [:]

        func asProcessOutput() -> ProcessOutput {
            .init(outputValues: [SwiftCompiler.outputObject: outputObject,
                                 SwiftCompiler.outputObjects: objects ?? outputObject,
                                 SwiftCompiler.outputModule: outputModule,
                                 SwiftCompiler.outputObjectiveCHeader: objectiveCHeader ?? outputModule,
                                 SwiftCompiler.outputCallGraph: callGraph ?? outputModule,
                                 SwiftCompiler.infoLog:      infoLog,
                                 SwiftCompiler.outputIncrementalState: incrementalState],
                  inputWireSpecs: [
                      SwiftCompiler.inputSourceFiles:    inputSourceFilesSpecs,
                      SwiftCompiler.inputFolderTrees:    inputFolderTreesSpecs,
                      SwiftCompiler.inputModuleMapFiles: inputModuleMapFilesSpecs,
                      SwiftCompiler.moduleScan:          moduleScanSpecs,
                      SwiftCompiler.precompiledModules:  precompiledModulesSpecs,
                  ],
                  reproducible: reproducible)
        }
    }

    // MARK: - Processing

    /// The Objective-C interface with the bridging header imported by its name, or an error
    /// when it names the sandbox anywhere else.
    ///
    /// swiftc writes `#import "<sandbox>/objc/Source/App-Bridging-Header.h"` into the
    /// interface of a module compiled with a bridging header: the absolute path it read the
    /// header from, which is this run's folder and a different one every run (B-77 item 4).
    /// The import names the header by its file name instead, which the target's sources find
    /// it by through their header map, as they find every other header of the target.
    static func interfaceNamingNoSandbox(hash: String, headerName: String, sandboxPath: String,
                                         bridgingHeader: String?) throws -> NodeValue {
        var text = try hash.resolveAsString()
        if let bridgingHeader, let name = Path(bridgingHeader).lastComponent {
            // Imported for Objective-C and included for C, each by the one path.
            text = text.replacingOccurrences(of: "\"\(sandboxPath)/\(bridgingHeader)\"", with: "\"\(name)\"")
        }
        let unprivate = sandboxPath.hasPrefix("/private/") ? String(sandboxPath.dropFirst("/private".count)) : sandboxPath
        guard !text.contains(sandboxPath), !text.contains(unprivate) else {
            return try ErrorDocument.engine(.toolOutputNamesItsSandbox(tool: "swiftc", file: headerName),
                                            subject: .source(path: headerName)).published()
        }
        return .value(try text.intern())
    }

    /// A compile's failure belongs to the module it builds.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.reportedSetting("moduleName", onPort: Self.configuration).map { .target(name: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let inputs = try SwiftCompilerInputs(input: input)
        var outputs = try process(inputs: inputs)
        // A run that made no state — a pass still finding the sources, a failure — keeps the
        // one it was handed, while the target compiles incrementally (B-172).
        if inputs.configuration.incremental, case .noValue = outputs.incrementalState,
           case .value(let previous)? = inputs.previousState {
            outputs.incrementalState = .value(previous)
        }
        return outputs.asProcessOutput()
    }

    /// Generates dynamic wire specs for all files inside each system-library
    /// folder manifest.  Wire key format: "<sandboxDirName>/<filename>".
    private func buildInputModuleMapFilesSpecs(moduleMapFolderManifests: [(String, FolderManifest)]) -> [String: GraphSpecNode] {
        var result: [String: GraphSpecNode] = [:]
        for (dirName, manifest) in moduleMapFolderManifests {
            for entry in manifest.entries where entry.isPinned && !entry.isFolder {
                let wireKey = Path(dirName) / entry.name
                result[wireKey.string] = .staticFile(at: (Path(manifest.baseFolderPath) / entry.name).string)
            }
        }
        return result
    }

    /// The platform's testing modules as search paths, `-F <platform>/Developer/Library/
    /// Frameworks` and `-I <platform>/Developer/usr/lib`, for the platform holding the SDK
    /// at `sdkPath`; those of the two folders that exist.
    ///
    /// Given to a package's target, as `swift build` gives them to every target it compiles
    /// and Xcode to a package target that links XCTest: a library may import XCTest or
    /// Testing — swift-syntax's `SwiftSyntaxMacrosTestSupport` imports both, SnapshotTesting
    /// imports XCTest on iOS — and without the paths it fails with `no such module 'XCTest'`.
    /// An app's target is not given them, as Xcode does not give them to one unless its
    /// settings enable testing search paths; a test bundle's target is
    /// (`findsTestingModules`). What the folders hold is part of the compiler's
    /// fingerprint (`SwiftCompilerPlugins`).
    static func testingSearchPaths(sdkPath: String) -> [(flag: String, folder: String)] {
        let developer = URL(fileURLWithPath: sdkPath)
            .deletingLastPathComponent()   // SDKs
            .deletingLastPathComponent()   // Developer
        // The SDK's own testing frameworks too — StoreKitTest is there on iOS — which the SDK's
        // fingerprint covers.
        let candidates = [("-F", developer.appendingPathComponent("Library/Frameworks").path),
                          ("-F", URL(fileURLWithPath: sdkPath).appendingPathComponent("Developer/Library/Frameworks").path),
                          ("-I", developer.appendingPathComponent("usr/lib").path)]
        return candidates.filter { FileManager.default.fileExists(atPath: $0.1) }.map { (flag: $0.0, folder: $0.1) }
    }

    // MARK: - The command, shared with the scan

    /// The module's language — what comes before `-c` — and the SDK's path it names. Shared
    /// by a compile, its indexing run and its module scan (#276), which see the module as
    /// the compile does.
    struct LanguageArguments {
        let arguments: [String]
        /// The arguments built from settings, so a swiftc diagnostic about one of them can
        /// name the key behind it (B-98).
        let settings: [SettingArgument]
        let sdkPath: String
    }

    static func languageArguments(configuration: SwiftCompilerConfiguration) throws -> LanguageArguments {
        var arguments = [String]()
        var settings = [SettingArgument]()
        let namespace = SwiftCompilerConfiguration.settingNamespace

        let sdk = configuration.sdk
        try verifySDKVersion(configuration.sdkVersion, sdk: sdk)

        guard let sdkPath = resolveSDKPath(sdk: sdk) else {
            throw ErrorCondition.sdkNotFound(sdk: sdk, key: "\(namespace).sdk")
        }
        arguments.append("-sdk");                            arguments.append(sdkPath)
        settings.append(.swiftSDK(key: "\(namespace).sdk", value: sdk))
        if configuration.packageName != nil || configuration.findsTestingModules {
            for searchPath in Self.testingSearchPaths(sdkPath: sdkPath) {
                arguments.append(searchPath.flag);           arguments.append(searchPath.folder)
            }
        }

        if let target = configuration.target {
            arguments.append("-target");                     arguments.append(target)
            settings.append(.swiftTarget(key: "\(namespace).target", value: target))
        }

        arguments.append("-module-name");                    arguments.append(configuration.moduleName)
        if let packageName = configuration.packageName {
            arguments.append("-package-name");               arguments.append(packageName)
        }

        if let languageMode = try swiftLanguageModeVersion(configuration.languageMode) {
            arguments.append("-swift-version");              arguments.append(languageMode)
        }
        if let defaultIsolation = configuration.defaultIsolation {
            arguments.append("-default-isolation");          arguments.append(defaultIsolation)
        }
        for feature in configuration.upcomingFeatures {
            arguments.append("-enable-upcoming-feature");    arguments.append(feature)
        }
        for feature in configuration.experimentalFeatures {
            arguments.append("-enable-experimental-feature"); arguments.append(feature)
        }
        for define in configuration.defines {
            arguments.append("-D");                          arguments.append(define)
        }

        if configuration.importsUnderlyingModule {
            arguments.append("-import-underlying-module")
        }

        if configuration.parseAsLibrary {
            arguments.append("-parse-as-library")
        }
        return LanguageArguments(arguments: arguments, settings: settings, sdkPath: sdkPath)
    }

    /// The object records its compilation directory; the canonical name keeps the
    /// sandbox's real one out of it. The module would serialize the search paths it was
    /// built with, sandbox root included; every consumer here is handed its own `-I`
    /// flags, so the serialized copy is dropped. `-no-serialize-debugging-options` is a
    /// frontend flag with no driver spelling. The module cache is the sandbox's.
    static let derivedStateArguments = ["-file-compilation-dir", ToolSandbox.canonicalRootName,
                                        "-Xfrontend", "-no-serialize-debugging-options",
                                        "-module-cache-path", moduleCachePath]

    /// What reads the sources: the search paths, the bridging header, the macros, the
    /// sources and the target's own flags. Shared by a compile, its indexing run and its
    /// module scan.
    static func searchAndSourceArguments(inputs: SwiftCompilerInputs) -> [String] {
        var arguments = [String]()
        if !inputs.moduleFiles.isEmpty {
            arguments.append("-I"); arguments.append(".")
        }

        // The module trees are merged into one folder, and that folder is on the import
        // path — as is every folder in it holding a module map, since a tree carries the
        // C targets' headers a .swiftmodule was built against, each under its own name.
        if !inputs.moduleTreeFiles.isEmpty {
            arguments.append("-I"); arguments.append("modules")
            var moduleMapDirsInTrees = Set<String>()
            for file in inputs.moduleTreeFiles where (file.filePath as NSString).lastPathComponent == "module.modulemap" {
                moduleMapDirsInTrees.insert((file.filePath as NSString).deletingLastPathComponent)
            }
            for dir in moduleMapDirsInTrees.sorted() {
                arguments.append("-I"); arguments.append(dir)
            }
        }

        // A binary target's framework is found as the SDK's are, by name on a framework
        // search path; its module map is inside it (B-77).
        if !inputs.frameworkTreeFiles.isEmpty {
            arguments.append("-F"); arguments.append(Self.frameworksFolder)
        }

        // Add -I flags for each system-library module map directory.
        var moduleMapDirs = Set<String>()
        for file in inputs.moduleMapFiles {
            let dir = (file.filePath as NSString).deletingLastPathComponent
            if !dir.isEmpty { moduleMapDirs.insert(dir) }
        }
        for dir in moduleMapDirs.sorted() {
            arguments.append("-I"); arguments.append(dir)
        }

        // The bridging header, and every folder holding a header beside it as a search
        // path for the importer's quoted imports. Relative, like every path here; the
        // module swiftc writes records the header it imported at its absolute path.
        // ISSUE: so an application's `.swiftmodule` names the sandbox. Nothing imports an
        // application's module and it is no product, so no build compares it, but it is
        // not the same bytes twice.
        if let bridgingHeader = inputs.bridgingHeader {
            let headerFolders = Set((inputs.objectiveCHeaderFiles + [bridgingHeader]).map {
                ($0.filePath as NSString).deletingLastPathComponent
            })
            for folder in headerFolders.sorted() {
                arguments.append("-Xcc"); arguments.append("-I\(folder)")
            }
            arguments.append("-import-objc-header"); arguments.append(bridgingHeader.filePath)
        }

        // Each package macro the target uses, by its sandbox-relative path and the module it
        // implements (B-80). A macro the toolchain or the platform ships is found by the
        // driver's default plugin paths, and needs nothing here (`SwiftCompilerPlugins`).
        for macro in inputs.macroExecutables {
            arguments.append("-load-plugin-executable"); arguments.append("\(macro.file.filePath)#\(macro.module)")
        }

        for sourceFile in inputs.sourceFiles {
            arguments.append(sourceFile.filePath)
        }

        arguments.append(contentsOf: inputs.configuration.unsafeFlags)
        arguments.append(contentsOf: inputs.configuration.arguments)
        return arguments
    }

    /// Everything a compile reads but its sources, as it places them.
    static func filesBesideTheSources(inputs: SwiftCompilerInputs) -> [FileNameAndContent] {
        inputs.moduleFiles + inputs.moduleTreeFiles + inputs.frameworkTreeFiles
            + inputs.moduleMapFiles + inputs.objectiveCHeaderFiles + (inputs.bridgingHeader.map { [$0] } ?? [])
            + inputs.includeTreeFiles.filter { included in !inputs.moduleMapFiles.contains { $0.filePath == included.filePath } }
            + inputs.macroExecutables.map(\.file)
    }

    /// The `.pcm` files an explicit compile loads (#276), and the arguments that load them.
    struct ExplicitModules {
        /// Every module the scan names, at `explicit-modules/<Name>.pcm`.
        let files: [FileNameAndContent]
        let arguments: [String]

        /// No module built from a textual interface — a binary module's or the SDK's — and
        /// none implicitly: `-disable-building-interface` fails the compile, naming the
        /// module, where swiftc would otherwise build it in its module cache and every clang
        /// module it imports with it, ignoring `-fno-implicit-modules`. The SDK's modules are
        /// the toolchain's prebuilt ones, which the module cache only points to. Every
        /// module's map, so that a module the importer loads resolves what its map says
        /// relative to the map's folder (`ClangPreprocessor`'s reason); and every module's
        /// `.pcm`, since a Swift module the compile loads — Foundation's overlay — needs its
        /// clang module whether the source names it or not. A bridging header read as text,
        /// not precompiled, as the scan read it (`SwiftModuleScanner.command`).
        init(scan: SwiftModuleScan, closure: TreeManifest) {
            files = closure.entries.map(\.asInputFile)
            var arguments = ["-disable-bridging-pch", "-Xfrontend", "-disable-building-interface", "-Xcc", "-fno-implicit-modules"]
            for moduleMap in Set(scan.modules.map(\.moduleMap).filter { !$0.isEmpty }).sorted() {
                arguments += ["-Xcc", "-fmodule-map-file=\(moduleMap)"]
            }
            for name in scan.modules.map(\.name).sorted() {
                arguments += ["-Xcc", "-fmodule-file=\(name)=\(SwiftModuleScan.modulePath(of: name))"]
            }
            self.arguments = arguments
        }
    }

    private func compile(inputs: SwiftCompilerInputs,
                         inputSourceFilesSpecs: [String: GraphSpecNode],
                         inputFolderTreesSpecs: [String: GraphSpecNode],
                         inputModuleMapFilesSpecs: [String: GraphSpecNode],
                         explicit: ExplicitModules?,
                         fromState: Bool = true, retryNote: String = "") throws -> SwiftCompilerOutputs {

        // A removed file the walk still demands stops the compile as a removed input stops
        // any node: never a compile of what is left.
        guard inputs.removedFiles.isEmpty else {
            throw NodeError.inputValueInError
        }

        guard !inputs.sourceFiles.isEmpty else {
            let error = try ErrorDocument.engine(.noSources, subject: .target(name: inputs.configuration.moduleName)).published()
            return .init(outputObject: error,
                         outputModule: error,
                         infoLog: .value(""),
                         inputSourceFilesSpecs: inputSourceFilesSpecs,
                         inputFolderTreesSpecs: inputFolderTreesSpecs,
                         inputModuleMapFilesSpecs: inputModuleMapFilesSpecs)
        }

        let moduleName      = inputs.configuration.moduleName
        let objectOutput    = "\(moduleName).o"
        let moduleOutput    = "\(moduleName).swiftmodule"

        let language = try Self.languageArguments(configuration: inputs.configuration)
        var arguments = language.arguments
        // The arguments built from settings, so a swiftc diagnostic about one of them can
        // name the key behind it (B-98).
        let settings = language.settings

        // A whole-module compile writes one object; a batch compile one per source, where
        // the map says, from `batchJobs` frontends at once.
        let isBatch = inputs.configuration.isBatch
        // Everything the compile reads but its sources, which an incremental state is only
        // used under when it is as it was (B-172).
        let otherFiles = Self.filesBesideTheSources(inputs: inputs) + (explicit?.files ?? [])
        let incremental = inputs.configuration.incremental
        // The compiler node's own version among them: a state another version made is not
        // this one's to trust.
        let stateInputs = incremental
            ? SwiftIncrementalState.inputs(configuration: "implementation \(Self.implementationVersion)\n" + inputs.configurationText, files: otherFiles)
            : ""
        let fingerprint = SwiftIncrementalState.fingerprint(ofInputs: stateInputs)
        // The state handed, when it may be used, and otherwise a line saying why not.
        var carried: SwiftIncrementalState?
        var stateNote = ""
        if incremental, fromState, let handed = SwiftIncrementalState(value: inputs.previousState) {
            if handed.fingerprint != fingerprint {
                stateNote = "Compiled clean: what the module reads besides its sources is not what its incremental state was made from:\n"
                          + handed.linesDiffering(from: stateInputs).map { "  \($0)" }.joined(separator: "\n") + "\n"
            } else if handed.runs >= inputs.configuration.incrementalCleanEvery {
                stateNote = "Compiled clean after \(handed.runs) incremental runs (incrementalCleanEvery).\n"
            } else {
                carried = handed
            }
        }
        // The imported modules the driver has to see as changed: an interface edit in a
        // module this one imports recompiles only the files that use what changed.
        let changedModules = Set(carried?.importedModulesDiffering(from: stateInputs) ?? [])
        if !changedModules.isEmpty {
            stateNote = "From the state, with \(changedModules.count) imported module(s) changed: "
                      + changedModules.sorted().map { ($0 as NSString).lastPathComponent }.prefix(5).joined(separator: ", ") + "\n"
        }
        let laidOtherFiles = changedModules.isEmpty ? otherFiles
            : otherFiles.map { changedModules.contains($0.filePath) ? $0.laidAsNew() : $0 }
        var outputFileMap: [FileNameAndContent] = []
        var stateFiles: [FileNameAndContent] = []
        let languageEnd = arguments.count
        arguments.append("-c")
        if isBatch {
            arguments.append("-enable-batch-mode")
            arguments.append("-j");                          arguments.append(String(inputs.configuration.batchJobs))
            arguments.append("-output-file-map");            arguments.append(Self.outputFileMapName)
            outputFileMap = [FileNameAndContent(filePath: Self.outputFileMapName,
                                                hash: try Self.outputFileMap(sources: inputs.sourceFiles.map(\.filePath),
                                                                             incremental: incremental).intern())]
            if incremental {
                arguments.append("-incremental")
                arguments.append("-enable-incremental-file-hashing")
                // The driver's remarks, which the log sums up as how many files it compiled.
                arguments.append("-driver-show-incremental")
                // Every path through a link that is the same on every run of this node: the
                // driver records the modules it imports by their absolute paths, and reads them
                // again on the next run, in a sandbox that has gone by then.
                arguments.append("-working-directory");      arguments.append(ToolSandbox.stableAliasToken)
            }
            // The state laid where the map says: each source's object, and every record,
            // writable — the driver writes over what it compiles again, and a file laid
            // from the store is read-only.
            if let carried {
                for source in inputs.sourceFiles {
                    if let object = carried.objects["\(source.filePath).o"] {
                        stateFiles.append(FileNameAndContent(filePath: "\(Self.objectsFolder)/\(source.filePath).o", hash: object,
                                                             mode: FileMetadata.defaultMode))
                    }
                }
                for (path, record) in carried.records.sorted(by: { $0.key < $1.key }) where !record.isEmpty {
                    // The module's own outputs at their paths: a driver that compiles nothing
                    // merges nothing, and leaves the module it finds there.
                    let laidAt = path.hasPrefix(SwiftIncrementalState.moduleOutputsPrefix)
                        ? String(path.dropFirst(SwiftIncrementalState.moduleOutputsPrefix.count))
                        : "\(SwiftIncrementalState.recordsFolder)/\(path)"
                    stateFiles.append(FileNameAndContent(filePath: laidAt, hash: record, mode: FileMetadata.defaultMode))
                }
            }
        } else {
            arguments.append("-whole-module-optimization")
        }
        if let optimisation = try swiftOptimisationFlag(inputs.configuration.optimisationLevel) {
            arguments.append(optimisation)
        }
        if inputs.configuration.debugInformation {
            arguments.append("-g")
            // Without the skeleton records -g adds for each imported Clang module, which name
            // its precompiled module by its path in this run's module cache, in the sandbox:
            // they lead a debugger to the module's types, and a dSYM made to symbolicate a
            // crash needs none of them.
            arguments.append(contentsOf: ["-Xfrontend", "-no-clang-module-breadcrumbs"])
        }
        if !isBatch {
            arguments.append("-o");                          arguments.append(objectOutput)
        }
        if inputs.configuration.emitsModule {
            arguments.append("-emit-module")
            arguments.append("-emit-module-path");           arguments.append(moduleOutput)
        }
        if let objectiveCHeaderName = inputs.configuration.objectiveCHeaderName {
            arguments.append("-emit-objc-header-path");      arguments.append(objectiveCHeaderName)
        }
        // No module interface: SwiftPM writes one only with library evolution, which
        // nothing here builds, and swiftc warns that it wants that — an error under a
        // package's `-warnings-as-errors` (NetNewsWire's `RSWeb`, B-77). Every consumer
        // imports the binary `.swiftmodule`.

        arguments.append(contentsOf: Self.derivedStateArguments)
        // What reads the sources rather than writes the outputs starts here, and what came
        // before `-c` is the module's language: the two an indexing run shares.
        let searchAndSourcesStart = arguments.count
        if let explicit {
            arguments.append(contentsOf: explicit.arguments)
        }
        arguments.append(contentsOf: Self.searchAndSourceArguments(inputs: inputs))

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: inputs.configuration.toolDescriptor,
                                                        namespace:  SwiftCompilerConfiguration.settingNamespace)

        // The call graph's index, written by a run of its own beside the compile, which it
        // leaves as it is (`SwiftCompilerCallGraph`). Waited for on every way out.
        let indexRun = inputs.configuration.callGraph
            ? SwiftIndexRun(tool: tool,
                            arguments: Array(arguments[..<languageEnd]) + Self.indexingArguments
                                     + Array(arguments[searchAndSourcesStart...]),
                            environment: inputs.configuration.environment,
                            inputFiles: inputs.sourceFiles + otherFiles)
            : nil
        defer { indexRun?.wait() }

        let result: SimplifiedToolExecuteResult
        do {
            result = try tool.execute(
                arguments: arguments,
                environment: incremental
                    ? inputs.configuration.environment.merging([ToolSandbox.stableAliasNameKey: stableAliasName]) { _, alias in alias }
                    : inputs.configuration.environment,
                inputFiles: inputs.sourceFiles + laidOtherFiles + outputFileMap + stateFiles,
                expectedOutputFileNames: (isBatch ? [] : [objectOutput]) + (inputs.configuration.emitsModule ? [moduleOutput] : [])
                                       + (inputs.configuration.objectiveCHeaderName.map { [$0] } ?? []),
                expectedOutputFolders: (isBatch ? [Self.objectsFolder] : []) + (incremental ? [SwiftIncrementalState.recordsFolder] : []))
        } catch where carried != nil {
            // A run from a state that could not be run, or whose outputs could not be read, may
            // be the state's doing as much as a failed compile.
            let note = "The incremental compile could not be completed (\(error)), and the module was compiled again, clean.\n"
            return try compile(inputs: inputs, inputSourceFilesSpecs: inputSourceFilesSpecs, inputFolderTreesSpecs: inputFolderTreesSpecs,
                               inputModuleMapFilesSpecs: inputModuleMapFilesSpecs, explicit: explicit,
                               fromState: false, retryNote: retryNote + note)
        }

        // Stored by the runner; an output the tool did not write is the empty object.
        let objectHash = isBatch ? try "".intern() : (result.outputFiles[objectOutput] ?? "")
        let objectEntries = isBatch
            ? (result.outputTrees[Self.objectsFolder] ?? [])
            : [TreeManifestEntry(path: objectOutput, hash: objectHash, mode: FileMetadata.defaultMode)]
        let moduleHash = result.outputFiles[moduleOutput] ?? ""
        var objectiveCHeader: NodeValue = .value(try "".intern())
        if let headerName = inputs.configuration.objectiveCHeaderName, let hash = result.outputFiles[headerName] {
            objectiveCHeader = try Self.interfaceNamingNoSandbox(hash: hash, headerName: headerName,
                                                                 sandboxPath: result.resolvedSandboxPath,
                                                                 bridgingHeader: inputs.bridgingHeader?.filePath)
        }

        // A run from a state that failed for anything but a diagnostic in a source may have
        // failed for the state: it runs again, clean, and the state goes (B-172).
        if result.exitCode != 0, carried != nil, !SwiftIncrementalState.failedOnASource(errorOutput: result.errorOutput) {
            let note = "The incremental compile failed with no diagnostic in a source, and the module was compiled again, clean:\n"
                     + result.errorOutput.split(separator: "\n").prefix(20).joined(separator: "\n") + "\n"
            return try compile(inputs: inputs, inputSourceFilesSpecs: inputSourceFilesSpecs, inputFolderTreesSpecs: inputFolderTreesSpecs,
                               inputModuleMapFilesSpecs: inputModuleMapFilesSpecs, explicit: explicit,
                               fromState: false, retryNote: retryNote + note)
        }
        // A run from a state that succeeded with no module — none, or an empty one — or no
        // object for a source, left
        // its dependents nothing to build on: the state's doing, so clean again.
        if result.exitCode == 0, carried != nil {
            let objects = Set((result.outputTrees[Self.objectsFolder] ?? []).map(\.path))
            let empty = try "".intern()
            let missing = (inputs.configuration.emitsModule && [nil, empty].contains(result.outputFiles[moduleOutput]) ? [moduleOutput] : [])
                        + inputs.sourceFiles.map { "\($0.filePath).o" }.filter { !objects.contains($0) }
            if !missing.isEmpty {
                let note = "The incremental compile left out \(missing.prefix(5).joined(separator: ", ")), "
                         + "and the module was compiled again, clean.\n"
                return try compile(inputs: inputs, inputSourceFilesSpecs: inputSourceFilesSpecs, inputFolderTreesSpecs: inputFolderTreesSpecs,
                                   inputModuleMapFilesSpecs: inputModuleMapFilesSpecs, explicit: explicit,
                               fromState: false, retryNote: retryNote + note)
            }
        }
        guard result.exitCode == 0 else {
            let error = try result.failureDocument(tool: "swiftc", subject: .target(name: moduleName), settings: settings).published()
            return .init(outputObject: error,
                         outputModule: error,
                         infoLog: .value(try result.infoOutput.intern()),
                         inputSourceFilesSpecs: inputSourceFilesSpecs,
                         inputFolderTreesSpecs: inputFolderTreesSpecs,
                         inputModuleMapFilesSpecs: inputModuleMapFilesSpecs)
        }

        var outputs = SwiftCompilerOutputs(outputObject: .value(objectHash),
                                           outputModule: .value(moduleHash),
                                           infoLog:      .value(try (retryNote + stateNote + result.infoOutput).intern()),
                                           inputSourceFilesSpecs: inputSourceFilesSpecs,
                                           inputFolderTreesSpecs: inputFolderTreesSpecs,
                                           inputModuleMapFilesSpecs: inputModuleMapFilesSpecs,
                                           objectiveCHeader: objectiveCHeader,
                                           callGraph: try callGraph(inputs: inputs, tool: tool, indexRun: indexRun?.result()),
                                           objects: .value(try TreeManifest(entries: objectEntries.sorted { $0.path < $1.path }).toJSON().intern()))
        // How many files the driver compiled, from a state or clean.
        if incremental {
            outputs.infoLog = .value(try (retryNote + stateNote + SwiftIncrementalState.summary(driverRemarks: result.errorOutput,
                                                                                             sources: inputs.sourceFiles.count,
                                                                                             fromState: carried != nil)
                                          + result.infoOutput).intern())
        }
        // The state the next run starts from: this run's objects and the driver's records,
        // one run further from a clean one than the state it was handed.
        if incremental {
            var objects: [String: String] = [:]
            for entry in objectEntries {
                if case .file(let hash, _) = entry.content {
                    objects[entry.path] = hash
                }
            }
            var records: [String: String] = [:]
            for entry in result.outputTrees[SwiftIncrementalState.recordsFolder] ?? [] {
                if case .file(let hash, _) = entry.content {
                    records[entry.path] = hash
                }
            }
            if inputs.configuration.emitsModule, !moduleHash.isEmpty {
                records[SwiftIncrementalState.moduleOutputsPrefix + moduleOutput] = moduleHash
            }
            if let headerName = inputs.configuration.objectiveCHeaderName, let header = result.outputFiles[headerName] {
                records[SwiftIncrementalState.moduleOutputsPrefix + headerName] = header
            }
            outputs.incrementalState = try SwiftIncrementalState(inputs: stateInputs, runs: carried.map { $0.runs + 1 } ?? 0,
                                                                 objects: objects, records: records).value()
            outputs.reproducible = carried == nil
        }
        return outputs
    }

    /// swiftc's output file map for a batch compile: each source's object under
    /// `objects/`, at the source's own path with `.o` after it, so two sources of one name
    /// in two folders write two objects. JSON with its keys sorted, so the map, an input,
    /// is the same bytes for the same sources.
    /// An incremental one also names each source's dependency record, and the module's,
    /// under `incremental/`.
    static func outputFileMap(sources: [String], incremental: Bool = false) throws -> String {
        var map: [String: [String: String]] = [:]
        for source in sources {
            map[source] = ["object": "\(objectsFolder)/\(source).o"]
            if incremental {
                // And the partial module each frontend writes, which the module is merged
                // from: the driver compiles again a file whose outputs are not all there.
                let records = "\(SwiftIncrementalState.recordsFolder)/\(source)"
                map[source]?["swift-dependencies"] = "\(records).swiftdeps"
                map[source]?["swiftmodule"] = "\(records).partial.swiftmodule"
                map[source]?["swiftdoc"] = "\(records).partial.swiftdoc"
                map[source]?["swiftsourceinfo"] = "\(records).partial.swiftsourceinfo"
            }
        }
        if incremental {
            map[""] = ["swift-dependencies": "\(SwiftIncrementalState.recordsFolder)/module.swiftdeps"]
        }
        let data = try JSONSerialization.data(withJSONObject: map, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func process(inputs: SwiftCompilerInputs) throws -> SwiftCompilerOutputs {
        // Scoped to the target's own roots: a subfolder manifest's base sits deeper, so
        // relative paths must be measured from where the target actually starts.
        let roots = inputs.inputFolderManifests.map(\.1)
        let scope = SourceScope(roots: roots.map(\.baseFolderPath),
                                sourcePaths: inputs.configuration.sourcePaths,
                                excludedPaths: inputs.configuration.excludedPaths)

        // Each folder's tree, asked for on the first run with the folder's own files; read
        // down into every folder the target's scope reaches once it has arrived (B-135). A
        // target's files are then known on the second run however deep they are, and a
        // flat target's on the first, as before.
        var inputFolderTreesSpecs: [String: GraphSpecNode] = [:]
        var allSourceFolders: [FolderManifest] = []
        for root in roots {
            inputFolderTreesSpecs[root.baseFolderPath] = .folderTree(at: root.baseFolderPath)
            guard let tree = inputs.inputFolderTrees[root.baseFolderPath] else {
                allSourceFolders.append(root)
                continue
            }
            let reached = try tree.folderManifests(at: root.baseFolderPath) { scope.includesFolder($0) }
            allSourceFolders += reached.keys.sorted().compactMap { reached[$0] }
        }

        // Only .swift files inside the target's scope are compiled.
        let inputSourceFilesSpecs = FolderTreeWalk.fileSpecs(of: allSourceFolders) {
            $0.hasSuffix(".swift") && scope.includesFile($0)
        }
        let inputModuleMapFilesSpecs = buildInputModuleMapFilesSpecs(moduleMapFolderManifests: inputs.moduleMapFolderManifests)

        // A run that has just found something is not finished: the new wires schedule
        // another run, and a compile now would be of a partial source set — a module its
        // importers compile against and then compile again (B-112). The compile waits for
        // the run that finds nothing new, which is one with every tree in.
        guard Set(inputSourceFilesSpecs.keys) == inputs.wiredSourceFiles,
              Set(inputFolderTreesSpecs.keys) == inputs.wiredFolderTrees,
              Set(inputModuleMapFilesSpecs.keys) == inputs.wiredModuleMapFiles else {
            let walking = NodeValue.noValue(reason: .pending)
            return .init(outputObject: walking,
                         outputModule: walking,
                         infoLog: .value(""),
                         inputSourceFilesSpecs: inputSourceFilesSpecs,
                         inputFolderTreesSpecs: inputFolderTreesSpecs,
                         inputModuleMapFilesSpecs: inputModuleMapFilesSpecs)
        }

        var demands = ExplicitDemands()
        do {
            let explicit = try explicitModules(inputs: inputs, sourceFilesSpecs: inputSourceFilesSpecs,
                                               moduleMapFilesSpecs: inputModuleMapFilesSpecs, demands: &demands)
            var outputs: SwiftCompilerOutputs
            switch explicit {
            case .waiting:
                let waiting = NodeValue.noValue(reason: .pending)
                outputs = .init(outputObject: waiting,
                                outputModule: waiting,
                                infoLog: .value(""),
                                inputSourceFilesSpecs: inputSourceFilesSpecs,
                                inputFolderTreesSpecs: inputFolderTreesSpecs,
                                inputModuleMapFilesSpecs: inputModuleMapFilesSpecs)
            case .implicit(let note):
                outputs = try compile(inputs: inputs,
                                      inputSourceFilesSpecs: inputSourceFilesSpecs,
                                      inputFolderTreesSpecs: inputFolderTreesSpecs,
                                      inputModuleMapFilesSpecs: inputModuleMapFilesSpecs,
                                      explicit: nil, retryNote: note)
            case .explicit(let modules):
                outputs = try compile(inputs: inputs,
                                      inputSourceFilesSpecs: inputSourceFilesSpecs,
                                      inputFolderTreesSpecs: inputFolderTreesSpecs,
                                      inputModuleMapFilesSpecs: inputModuleMapFilesSpecs,
                                      explicit: modules)
            }
            outputs.moduleScanSpecs = demands.moduleScan
            outputs.precompiledModulesSpecs = demands.precompiledModules
            return outputs
        } catch {
            // A machine that cannot be written stops the build; a state an input stood in is
            // published as that state, as the engine publishes it for a thrown one.
            if error is UnrecoverableError {
                throw error
            }
            let errorNodeValue: NodeValue
            if let state = (error as? NodeError)?.publishedState {
                errorNodeValue = .noValue(reason: state)
            } else {
                errorNodeValue = try ErrorDocument.thrown(error, subject: .target(name: inputs.configuration.moduleName)).published()
            }
            var outputs = SwiftCompilerOutputs(outputObject: errorNodeValue,
                                               outputModule: errorNodeValue,
                                               infoLog: .value(""),   // empty content never reaches the store
                                               inputSourceFilesSpecs: inputSourceFilesSpecs,
                                               inputFolderTreesSpecs: inputFolderTreesSpecs,
                                               inputModuleMapFilesSpecs: inputModuleMapFilesSpecs)
            outputs.moduleScanSpecs = demands.moduleScan
            outputs.precompiledModulesSpecs = demands.precompiledModules
            return outputs
        }
    }

    // MARK: - Explicit modules (#276, milestone 3)

    /// The scan and the builders a compile with `explicitModules` asks for.
    struct ExplicitDemands {
        var moduleScan: [String: GraphSpecNode] = [:]
        var precompiledModules: [String: GraphSpecNode] = [:]
    }

    /// How the compile loads its clang modules.
    enum ModuleLoading {
        /// From its module cache, as without the setting; `note` says why, for the log.
        case implicit(note: String)
        /// A scan or a module build has not arrived.
        case waiting
        /// From the `.pcm` files built for it.
        case explicit(ExplicitModules)
    }

    /// With `explicitModules`, up to three passes once every source is in, as the
    /// preprocessor's: the scan of the module is asked for; with the scan in, a build of each
    /// module no other module it names imports, whose dependencies' builds are inside its
    /// spec; with every build in, the compile loads the `.pcm` files they made.
    ///
    /// A scan naming a Swift module built from a textual interface — a binary framework's
    /// `.swiftinterface` with no compiled module beside it — leaves the compile implicit:
    /// swiftc builds such a module in its module cache, and every clang module the module
    /// imports with it, whatever the compile's own `-fno-implicit-modules` says; and a compile
    /// is explicit for every clang module or for none (the design's finding 9).
    /// ISSUE: such a module as a node of its own is B-160's.
    private func explicitModules(inputs: SwiftCompilerInputs,
                                 sourceFilesSpecs: [String: GraphSpecNode],
                                 moduleMapFilesSpecs: [String: GraphSpecNode],
                                 demands: inout ExplicitDemands) throws -> ModuleLoading {
        // A target with no sources compiles nothing, which the compile says.
        guard inputs.configuration.explicitModules, !inputs.sourceFiles.isEmpty else {
            return .implicit(note: "")
        }
        demands.moduleScan = [Self.moduleScanWire: SwiftModuleScanner.spec(demandedBy: inputs.processInput,
                                                                           sourceFiles: sourceFilesSpecs,
                                                                           moduleMapFiles: moduleMapFilesSpecs)]
        guard let scanHash = try Self.arrived(inputs.moduleScanValue) else {
            return .waiting
        }
        let scan: SwiftModuleScan = try TypeRegistry.decodeAndCast(encodedJSON: try scanHash.resolveAsString())
        guard scan.interfaceModules.isEmpty else {
            return .implicit(note: "Compiled with implicit modules: \(scan.interfaceModules.joined(separator: ", ")) "
                                 + "would be built from a textual interface (ISSUE: B-160).\n")
        }

        var builders = try SwiftClangModuleBuilderSpecs(scan: scan, inputs: inputs, moduleMapFilesSpecs: moduleMapFilesSpecs)
        let roots = scan.roots
        for name in roots {
            demands.precompiledModules[name] = try builders.spec(of: name).port(SwiftClangModuleBuilder.closure)
        }
        var merge = TreeMerge()
        var awaited = false
        for name in roots {
            guard let closureHash = try Self.arrived(inputs.precompiledModuleValues[name]) else {
                awaited = true
                continue
            }
            let closure: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try closureHash.resolveAsString())
            if let collision = merge.add(closure.entries, from: name) {
                throw collision
            }
        }
        guard !awaited else {
            return .waiting
        }
        return .explicit(ExplicitModules(scan: scan, closure: merge.manifest))
    }

    /// The hash a wire carries once it has arrived; nil for a wire not there or not yet
    /// produced, and what stopped it, thrown, for one that failed.
    static func arrived(_ value: NodeValue?) throws -> DataObjectHash? {
        switch value {
        case nil, .noValue(.pending)?, .noValue(.initializing)?, .noValue(.inputNotProduced)?:
            return nil
        case .value(let hash)?:
            return hash
        case .noValue?:
            return try value?.expectValue()
        }
    }
}

extension SwiftCompiler {
    /// The name of this node's stable alias (`ToolSandbox.stableAliasToken`): unique to the
    /// node and the engine's home, so no two runs at once share one, and the same on every
    /// run of the node, which is what lets its incremental state name the paths it read.
    var stableAliasName: String {
        let identity = "\(SemelPaths.root.path):\(thisNode.id ?? 0)"
        return "swift-" + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined().prefix(32)
    }
}
