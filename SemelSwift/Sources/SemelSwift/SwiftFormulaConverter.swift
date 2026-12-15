// SwiftFormulaConverter.swift
// SemelCore
//
// Converts a `swift package dump-package` JSON manifest into a .fmla formula
// string that ProjectBuilder can consume as its projectFile input.
//
// Wire topology:
//   Folder(path: 'input:/.../MyPkg').manifest -> SwiftFormulaConverter.packageFolder
//   SwiftPackageReader.packageJSON                 -> SwiftFormulaConverter.packageJSON
//   SwiftFormulaConverter.formula                      -> ProjectBuilder.projectFile
//
// `packageFolder` is wired to a Folder.manifest rather than stored as a
// property so the node re-runs whenever files are added to or removed from the
// package root (e.g. a new Sources/NewTarget directory appears). The package
// path is read from FolderManifest.baseFolderPath at process time.
//
// External package dependencies are resolved iteratively via the dynamic
// `externalPackageJSONs` port.  After parsing the root Package.swift the node
// returns SwiftPackageReader wire specs for each fileSystem dep it
// finds; when those manifests arrive the process repeats for their own deps,
// and so on until the full transitive closure is wired.  Packages no longer
// referenced are automatically unwired by applySpecs.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

struct SwiftFormulaConverter: Node {
    public static let kind: UInt = 24

    static let packageFolder        = "packageFolder"
    static let packageJSON          = "packageJSON"
    static let formulaOutput        = "formula"
    static let infoLog              = "infoLog"
    static let externalPackageJSONs = "externalPackageJSONs"
    /// The subtree manifest of every compilable target's folder, root and dependencies
    /// alike, keyed by folder path (B-135). A package manifest says nothing about a target's
    /// language; the folder does: C sources and no Swift make it a C target (B-54), built
    /// through the clang nodes. And the folders below it say which resources it carries —
    /// a catalog at its top, `Resources/en.lproj` two levels down (B-77) — so the whole
    /// tree is asked for, on one wire, and has arrived on the next pass however deep it is.
    static let targetFolders        = "targetFolders"
    /// The manifest of every package folder with a target that names no `path:`, and of
    /// each of SwiftPM's predefined source folders it holds, keyed by path: what the
    /// target's folder is found in (`DefaultTargetFolders`, B-143).
    static let targetFolderParents  = "targetFolderParents"
    /// The folder of every dependency package whose manifest has not arrived, keyed by
    /// path, wired for as long as the converter waits for it. The value is never read: the
    /// wire is how the stall names what it waits for, typed. A folder nobody has pushed
    /// that a node needs is a source the settle reports by path, so `build` pushes the
    /// whole package in one round rather than the reader's `Package.swift` and then each
    /// target folder, a settle apiece (B-110).
    static let awaitedPackageFolders = "awaitedPackageFolders"
    /// The lock beside every package read from the root's `Dependencies` folder, keyed by
    /// the lock's path, and the pushed content root of each whose lock is there, keyed by
    /// the package's folder (B-06, `DependencyLockCheck`), with its whole root beside it,
    /// read only to name what a failed lock did not compare (B-143).
    static let dependencyLocks             = "dependencyLocks"
    static let dependencyContentRoots      = "dependencyContentRoots"
    static let dependencyWholeContentRoots = "dependencyWholeContentRoots"
    /// The Swift linker's settings, the root's config as the product's linker reads it,
    /// asked for only when a manifest has a linker or Swift setting conditional on a
    /// platform: its `sdk` is the platform being built, which says whether the setting holds
    /// (B-55, B-77). One question for both: `prepare` writes the compiler's and the linker's
    /// `sdk` together, and the product the compile goes into is linked for the linker's.
    static let linkerConfiguration    = "linkerConfiguration"
    /// The clang preprocessor's settings, the root's config as a target's preprocessor reads
    /// it, asked for with the manifests and waited for only when a target compiles
    /// Objective-C, the one language whose compiles load modules: its `explicitModules`,
    /// unless `false`, says they load the `.pcm` files their preprocessor built, which leaves
    /// them wired to no module tree (#276).
    static let preprocessorConfiguration = "preprocessorConfiguration"
    /// The trees a binary target's `.xcframework` is found in, keyed by path (B-77): a
    /// `path:` one's own folder, or for a downloaded or zipped one the package folder,
    /// whose tree says whether `semel-artifacts/<Target>` is there and what it holds. The
    /// package's tree and never the folders below it: a folder asked for under a vendored
    /// package that is not there would be a ghost its content root folds, failing the lock
    /// (B-133), and a tree is read, not demanded, below the folder it is asked of (B-135).
    static let binaryArtifactFolders  = "binaryArtifactFolders"
    /// The `semel.rust` beside each package, keyed by path (B-172): one that is there says a
    /// binary target is a Rust crate cargo builds; one nobody pushed says none is.
    static let crateDeclarations      = "crateDeclarations"

    /// The folder in a package where `semel-swift prepare` puts a binary target's artifact,
    /// one folder per target.
    static let artifactsFolderName    = DependencyLock.artifactsFolderName

    /// The clang nodes a C target is built through. Named rather than imported: this
    /// package does not depend on SemelClang, and a formula names a node by type name.
    static let clangPreprocessorNamespace = derivedSettingNamespace(forTypeName: "ClangPreprocessor")
    static let clangCompilerNamespace     = derivedSettingNamespace(forTypeName: "ClangCompiler")

    /// The Apple nodes a target's resources are built through, named the same way; the
    /// Apple package pins its namespaces under `apple.` rather than deriving them, so the
    /// names are spelled here and `SemelApple`'s tests hold them to these (B-77).
    static let assetCatalogCompilerNamespace  = "apple.assetCatalogCompiler"
    /// The asset catalog compiler's literals asking for the catalogs' Swift symbols, as
    /// `AssetSymbolSettings` in `SemelApple` reads them; spelled here because a toolchain
    /// package does not import another.
    static let assetSymbolsLiteral            = "swiftAssetSymbols"
    static let assetSymbolBundleLiteral       = "assetSymbolBundleIdentifier"
    static let assetSymbolExtensionsLiteral   = "swiftAssetSymbolExtensions"
    /// Xcode's name for the file of symbols, which the compiler keys it by, and the port
    /// the asset catalog compiler publishes it on.
    static let assetSymbolsFile               = "GeneratedAssetSymbols.swift"
    static let assetSymbolsPort               = "swiftAssetSymbols"
    static let stringCatalogCompilerNamespace = "apple.stringCatalogCompiler"
    static let ibToolCompilerNamespace        = "apple.ibToolCompiler"

    /// Emitted formula text changed for the same inputs: every product gained a
    /// `bundles_<Product>()` func and a target with resources a bundle (B-77); at 3, a
    /// target's literals are a `SettingsLiteral` under a `ConfigMerger` where they were a
    /// `Configuration`'s properties, in the formula and in the reader it demands (B-120);
    /// at 4, a C target's sources are one `**` for-each with its exclusions as `except`,
    /// and its public headers follow `publicHeadersPath` (B-55); at 5, a stall demands the
    /// folder of each package it waits for (B-110); at 6, it demands the lock and the
    /// content root of every vendored package, and a mismatch is its error (B-06); at 7, a
    /// declared resource's dot segments are resolved (B-125); at 8, a target at its
    /// package's root demands the package folder by its own name, and a C target's
    /// `.headerSearchPath` folders are header folders and its resources a bundle (B-134);
    /// at 9, a binary target is named as not built rather than compiled, and the target
    /// folders are demanded before the lock is compared, on every pass whatever it says
    /// (B-133); at 10, every product has a `linking_<Product>()` func of its link
    /// requirements, wired to its own linker when it has any, a C target's assembly is
    /// compiled, and the linker's settings are demanded when a linker setting is
    /// conditional on a platform (B-55); at 11, a C target reaches Swift as a header tree on
    /// `moduleTrees` with the module map SwiftPM would write when it has none, and a C
    /// target with Objective-C is preprocessed and compiled with modules and ARC (B-55, B-77);
    /// at 12, a binary target's `.xcframework` is found through `binaryArtifactFolders`,
    /// its slice chosen by an `XCFrameworkSliceSelector`, and every product has a
    /// `frameworks_<Product>()` func, a product vending only binary targets its funcs and
    /// no linker (B-77); at 13, a target's upcoming and experimental features, `.define`s
    /// and `unsafeFlags` reach its compiler, a `swiftSettings` entry conditional on a
    /// platform is decided for the one being built, and a target declaring no language
    /// mode compiles in its package's, from the tools version or `swiftLanguageModes` (B-77);
    /// at 14, a xib or a storyboard among a target's resources is compiled into its bundle
    /// by ibtool rather than copied (B-77); at 15, a target's folder and a binary target's
    /// package are asked for as trees, one wire each, where their subfolders were walked a
    /// level a pass (B-135); at 16, a `byName` dependency on another package waits only for
    /// the package of that name, not for every dependency the manifest declares, every
    /// target compiles with `SWIFT_PACKAGE` defined and its package named, and a `.docc`
    /// catalog is not walked (B-77); at 17, a target dependency or a setting behind a trait
    /// the package does not enable by default is neither waited for nor linked; at 18, each
    /// product's bundles are also defined laid out for the Mac, `macBundles_<Product>()`
    /// (B-77); at 19, every product has an `embedded_<Product>()` func, its binary targets'
    /// dynamic frameworks, which an app embeds where it embedded `frameworks_<Product>()`
    /// (B-77 item 12); at 20, a Swift target with build-tool plugins and no Swift source of
    /// its own is the conversion's error, naming the target and its plugins, where it was
    /// compiled with nothing to compile (B-77 item 3); at 21, a vendored package's lock is
    /// compared with its folder's pushed content root, and its whole root is asked for to
    /// name what that leaves out; a target that names no folder is found under SwiftPM's
    /// predefined folders from their manifests, and a declared resource its folder lacks is
    /// named rather than asked for (B-143).
    /// 22: a failure is published as an `ErrorDocument`, the typed value a client renders,
    /// where it was a sentence (B-145).
    /// 23: a macro target is compiled and linked as an executable, `macroExecutable<Target>()`,
    /// which every compile reaching it loads on `macroExecutables`; a walk for what a
    /// product imports or links stops at a macro; and a manifest with a macro asks for the
    /// platform, a macro reached in a build for another than the Mac being the conversion's
    /// error (B-80).
    /// 24: a `.headerSearchPath` climbing out of the target's folder is resolved against it,
    /// and a header folder when it reaches a folder the walk found or an ancestor of the
    /// target inside its package; an Objective-C target's compiler loads the modules of the
    /// C targets it reaches (B-77 item 4).
    /// 25: an Objective-C target's preprocessor is given the module maps SwiftPM writes for
    /// the C targets it reaches, and both stages the Objective-C interface of each Swift
    /// target it reaches, which a product now compiles and links (B-77 item 4).
    /// 26: the reader it demands for a package is wired to the package's folder as well as
    /// its `Package.swift`, and lays the version-specific manifests the folder holds (B-80).
    /// 27: a target at its package's root leaves the manifest files out of its sources; a
    /// target's asset catalogs are compiled in one run, `assets<Target>()`, and a Swift
    /// target compiles the Swift that run writes for their symbols; the flat resource
    /// bundle has an Info.plist, and both state the package's `defaultLocalization` (B-77,
    /// Backyard Birds).
    /// 28: a C target with resources and Objective-C sources compiles the bundle accessor
    /// SwiftPM generates for it, `ResourceBundleAccessorWriter`'s source, and every source
    /// of it is preprocessed with the accessor's header as its `prefixHeader`, so
    /// `SWIFTPM_MODULE_BUNDLE` is defined (B-55 item 8).
    /// 29: the accessor's two files are under the input root's `.DerivedSources`, outside
    /// every target's folder, so no umbrella directory takes the header into a module (B-165).
    /// 30: of a package depended on — vendored, or reached from the converted one — only
    /// the targets its products reach name the packages to wait for, so Firebase's OCMock,
    /// used by regular targets no product holds, is not (B-172).
    /// 31: it demands a `semel.rust` beside every package, and a binary target one declares
    /// a crate is built by `CargoLibrary` in the slice selector's place, its UniFFI bindings
    /// by `UniffiBindgen` and compiled into the target that holds them (B-172).
    /// 32: a Swift target's objects are linked as its compiler's tree, on `objectTrees`, and
    /// a product's objects tree holds each target's (B-172).
    /// 33: with `tests: 'true'`, the converted package's test targets' folders are asked
    /// for, with the platform, and each is built into a `<Target>.xctest/` product — the
    /// package's targets it reaches compiled again with testing enabled — and run by a
    /// `TestBundleRunner`, `<Target>.result`, reading the `testData` folders (B-172).
    /// 34: with `testCallList`, the tests' own modules are compiled for their call graphs,
    /// a `TestCallWalker` decides which classes the runner runs, and `<Target>.calls` is
    /// its report (B-172).
    /// 35: a crate's vendored crates include each one's `.cargo-checksum.json`, which `**`
    /// passes over, so cargo accepts them.
    /// 36: the tests' own modules are walked with or without `testCallList`, which is the
    /// project's list over the shipped one (the test-leaves design, step 4).
    /// 37: `configuration: 'release'` compiles every Swift target optimised, whole-module and
    /// with debug information, as `swift build -c release` and Xcode's Release do.
    /// 38: and a release build's C-family targets at `-Os`, the compile with DWARF.
    /// 39: with `tests: 'true'` in a debug build, the package's targets the tests reach are
    /// compiled once, testing enabled and their call graphs asked for, for the products and
    /// the tests alike; a release build still compiles them again for the tests.
    /// 40: an executable target a dependency names is linked into a test bundle only, never
    /// into another product.
    /// 41: a target's `.defaultIsolation` reaches its compiler, `defaultIsolation`.
    /// 42: a package is built with the traits its dependents ask for, `.package(…, traits:)`,
    /// computed over `workspaceRoots` when given, and each trait a package is built with is
    /// a compilation condition of its Swift targets (SE-0450).
    /// 43: an Objective-C target's compiles are wired to their preprocessor's
    /// `precompiledModules`, the modules it built with `explicitModules` (#276).
    /// 44: the paths a target's `resources:` declare are among its compiles' exclusions,
    /// so a copied folder of `.swift` files is not compiled into the target.
    /// 45: a package with Objective-C asks for the clang preprocessor's settings, and with
    /// `explicitModules` its compiles are wired to no module tree (#276).
    /// 46: every package asks for the settings, which pass on, and settings that do not
    /// state `explicitModules` wire no module tree either; `false` wires them.
    public static let implementationVersion = 46

    /// The config namespaces a formula this converter emits selects from. `prepare`
    /// writes a block for each of these and no other, because a block nothing reads is
    /// reported as unused keys on every build. A package's objects go into an archive
    /// or the Swift linker's product, so `clang.linker` is not among them. A target's
    /// asset catalogs are compiled whenever the target is, for the symbols its compile
    /// reads, so their compiler is.
    static let configNamespaces: [String] = swiftConfigNamespaces + clangConfigNamespaces + [assetCatalogCompilerNamespace]

    /// What every package's formula selects from.
    static let swiftConfigNamespaces: [String] = [
        SwiftPackageReaderConfiguration.settingNamespace,
        SwiftCompilerConfiguration.settingNamespace,
        SwiftLinkerConfiguration.settingNamespace,
    ]

    /// What a formula selects from only when the tree has a C-family target (B-110): a
    /// block for a tool nothing runs is reported as unused keys on every build.
    static let clangConfigNamespaces: [String] = [clangPreprocessorNamespace, clangCompilerNamespace]

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    // packageFolder and packageJSON are dynamic rather than required because the node
    // wires them itself when a formula names the package by path —
    // `include SwiftFormulaConverter(path: <.>).formula` — and a required port has to be
    // wired before the node exists. Wired explicitly, the older form, they work the same.
    public static let descriptor = NodeDescriptor(
        inputPorts: [
            .dynamic(packageFolder),
            .dynamic(packageJSON),
            .dynamic(externalPackageJSONs),
            .dynamic(targetFolders),
            .dynamic(awaitedPackageFolders),
            .dynamic(dependencyLocks),
            .dynamic(dependencyContentRoots),
            .dynamic(dependencyWholeContentRoots),
            .dynamic(targetFolderParents),
            .dynamic(linkerConfiguration),
            .dynamic(preprocessorConfiguration),
            .dynamic(binaryArtifactFolders),
            .dynamic(crateDeclarations),
        ],
        outputPorts: [formulaOutput, infoLog],
        // A lock nobody wrote is a state the converter reads — it says so in a notice and
        // builds — so the report does not name the unpushed file as a failure.
        inputPortsToleratingAbsentValue: [dependencyLocks, crateDeclarations],
        formulaFolderProperty: rootProperty
    )

    /// The wires a `path` property stands for: the package folder's manifest, and a reader
    /// over its `Package.swift` that selects its settings from the config beside the
    /// package. Empty when the node was wired explicitly instead.
    ///
    /// The reader shells out to a toolchain, so it needs the same `toolDescriptor` settings
    /// every other tool does. This is the first node of every Swift build: wired to an
    /// empty `SettingsLiteral()` it fails before the manifest is ever read.
    private var selfWiringSpecs: [String: [String: GraphSpecNode]] {
        guard let packageFolder = thisNode.properties["path"] else {
            return [:]
        }
        let manifestPath = "\(packageFolder)/Package.swift"
        return [
            Self.packageFolder: [packageFolder: .folderManifest(at: packageFolder)],
            Self.packageJSON:   [manifestPath: Self.packageReaderSpec(packageFilePath: manifestPath,
                                                                     rootPackageFolder: buildRoot(defaultingTo: packageFolder))],
        ]
    }

    /// Where the build's config file and vendored dependencies live: the `root` property,
    /// `SwiftFormulaConverter(path: <Timeline>, root: <.>)`. Several packages included by
    /// one formula share one `Dependencies` folder and one `semel.config` this way, instead
    /// of vendoring and compiling their common closure once per package (B-56). Sources are
    /// never affected: a target's files are under its package whatever the root.
    ///
    /// A formula that leaves `root` out has its own folder filled in by its builder
    /// (`formulaFolderProperty`), never the package's: a formula naming a vendored package
    /// by its path, `SwiftFormulaConverter(path: <Dependencies/X>)`, would otherwise read
    /// `semel.config` and `semel.machine.config` from inside the copy, where nobody pushes
    /// either. Only a converter no formula named — one a test wires by hand — has no root,
    /// and takes its package's folder.
    private func buildRoot(defaultingTo packageFolder: String) -> String {
        thisNode.properties[Self.rootProperty] ?? packageFolder
    }

    /// Whether `packageFolder` is a vendored copy, under the build root's Dependencies
    /// folder, where `semel-swift prepare` puts what SwiftPM fetched.
    private func isVendored(_ packageFolder: String, root: String) -> Bool {
        packageFolder.hasPrefix("\(root)/\(Self.dependenciesFolderName)/")
    }

    /// The property `buildRoot` reads.
    static let rootProperty = "root"

    /// `workspaceRoots: 'input:/App/Packages/Search,input:/App/Packages/Storage'`: every
    /// package of the workspace this one is built in, comma-separated and sorted, each
    /// relative to the build root unless in the input file system. Xcode resolves package
    /// traits once for its whole workspace, while `XcodeFormulaEmitter` includes each
    /// package as a conversion of its own; a package that is a root in one conversion and
    /// a dependency in another would otherwise be built with its defaults in the first and
    /// with what its dependents ask for in the second, two definitions of each of its funcs
    /// that the merge refuses. Each conversion therefore computes every package's traits
    /// from all these roots (`TraitWalk`), and builds only what its own package reaches.
    /// Without the property the converted package is its own workspace.
    static let workspaceRootsProperty = "workspaceRoots"

    /// The packages traits are computed from: `workspaceRoots` and the converted package,
    /// which is always a root of its own conversion, sorted.
    func workspaceRoots(packageFolder: String, root: String) throws -> [String] {
        guard let text = thisNode.properties[Self.workspaceRootsProperty], !text.isEmpty else {
            return [packageFolder]
        }
        var workspaceFolders: Set<String> = [packageFolder]
        for entry in text.split(separator: ",") {
            let written = entry.trimmingCharacters(in: .whitespaces)
            let folder = written.hasPrefix(FileSystemName.input + "/") ? written : resolveRelativePath(written, from: root)
            // A folder that climbs out of the file system resolves to nothing.
            guard !written.isEmpty, !folder.isEmpty else {
                throw ErrorCondition.settingNotAccepted(key: Self.workspaceRootsProperty, value: text,
                                                        accepted: ["package folders, comma-separated"])
            }
            workspaceFolders.insert(folder)
        }
        return workspaceFolders.sorted()
    }

    // MARK: - Tests (B-172)

    /// `tests: 'true'`: the converted package's test targets are built too, each into a
    /// `<Target>.xctest/` tree product, and run by a `TestBundleRunner` whose result is the
    /// product `<Target>.result` — the graph's own test, run again only when what it reads
    /// changes (FUTURE 11). A formula's choice, as `XcodeProjectConverter`'s `tests` is:
    /// building the tests compiles every target they reach with testing enabled, for
    /// `@testable import`, and asks for its call graph — in a debug build the products'
    /// own compiles, as `swift build` enables testing in debug; in a release build a
    /// second compile beside each product's, which a build of the products alone has no
    /// use for. Only the converted package's tests, never a dependency's, and never a
    /// vendored package's converted on its own: SwiftPM runs a root package's tests alone.
    static let testsProperty = "tests"

    /// `testData: 'testdata=input:/Models/testdata'`: folders the tests read outside
    /// their resources, each laid in the run's working folder under the name before the
    /// `=`, comma-separated. A test that finds its data through `#filePath` reads it at a
    /// path computed from where its source was compiled, which lands relative to the run's
    /// folder; which folders those are is the package's to say, never guessed. A folder not
    /// in the input file system is relative to the build root.
    static let testDataProperty = "testData"

    /// `testCallList: 'input:/Models/semel.test-calls'`: the project's list of which
    /// outside calls a test may make, over the one Semel ships (`TestCallList.shipped`, the
    /// test-leaves design). Optional: for the code the walk cannot read and the SDK does not
    /// hold, another package's modules or a binary framework. With or without it, each test
    /// target's own modules are compiled for their call graphs too, a `TestCallWalker`
    /// decides which test classes may be a node, its report is the product
    /// `<Target>.calls`, and the runner runs only those classes; the rest are a client's
    /// to run (B-172).
    static let testCallListProperty = "testCallList"
    static let testCallWalkerNode   = "TestCallWalker"

    var includesTests: Bool { thisNode.properties[Self.testsProperty] == "true" }

    /// `configuration: 'release'`: the package built as `swift build -c release` builds it,
    /// and as Xcode builds a package for any configuration but Debug — each Swift target
    /// optimised for speed, compiled as one module, with DWARF for the dSYM of what links it.
    /// Literals over the project's config, which may choose batch compiles for development.
    /// `debug`, the default, leaves the code generation to that config, as before.
    static let configurationProperty = "configuration"

    var isReleaseBuild: Bool {
        get throws {
            switch thisNode.properties[Self.configurationProperty] ?? "debug" {
            case "debug": return false
            case "release": return true
            case let other:
                throw ErrorCondition.settingNotAccepted(key: Self.configurationProperty, value: other, accepted: ["debug", "release"])
            }
        }
    }

    /// What a release build adds to a Swift target's compile.
    static let releaseCodeGeneration = ["optimisationLevel": "speed", "compilationMode": "wholeModule", "debugInformation": "true"]
    /// And to a C-family target's: optimised for size, as Xcode's Release builds a package's
    /// C (`GCC_OPTIMIZATION_LEVEL` `s`), with DWARF; the preprocessing is told the level,
    /// for the macros it defines.
    static let releaseClangCompile = ["optimisationLevel": "s", "debugInformation": "true"]
    static let releaseClangPreprocess = ["optimisationLevel": "s"]

    /// The platform a test bundle is built and run in, as SwiftPM names it: the Mac that
    /// builds, where `xctest` runs it.
    static let testPlatform = "macos"

    /// The node running a test bundle, and its settings, named as `SemelApple` registers
    /// them: this package does not depend on it.
    static let testBundleRunnerNode      = "TestBundleRunner"
    static let testBundleRunnerNamespace = "apple.testBundleRunner"

    /// What `prepare` writes for a package whose tests a formula may ask for: the runner's
    /// settings, and the string catalog compiler's, since the test bundle carries every
    /// resource bundle its code reads, which a build of the products alone never makes.
    static let testConfigNamespaces = [testBundleRunnerNamespace, stringCatalogCompilerNamespace]

    /// The test targets a conversion builds, by name in manifest order, and the folders
    /// their runs read (`testDataProperty`).
    struct TestBuild {
        var targets: [String] = []
        var data: [(name: String, folder: String)] = []
        /// The project's call list (`testCallListProperty`), nil when it keeps none.
        var callList: String?
    }

    /// The call list's path, nil without the property; relative to the build root unless in
    /// the input file system, as a `testData` folder is.
    func testCallList(root: String) throws -> String? {
        guard let text = thisNode.properties[Self.testCallListProperty]?.trimmingCharacters(in: .whitespaces),
              !text.isEmpty else {
            return nil
        }
        let path = text.hasPrefix(FileSystemName.input + "/") ? text : resolveRelativePath(text, from: root)
        guard !path.isEmpty else {
            throw ErrorCondition.settingNotAccepted(key: Self.testCallListProperty, value: text,
                                                    accepted: ["the path of the project's test call list"])
        }
        return path
    }

    /// The `testData` folders as name and folder path, in the order written; empty without
    /// the property.
    func testDataFolders(root: String) throws -> [(name: String, folder: String)] {
        guard let text = thisNode.properties[Self.testDataProperty], !text.isEmpty else {
            return []
        }
        return try text.split(separator: ",").map { entry in
            let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let folder = parts.count == 2
                ? (parts[1].hasPrefix(FileSystemName.input + "/") ? parts[1] : resolveRelativePath(parts[1], from: root))
                : ""
            // A folder that climbs out of the file system resolves to nothing.
            guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty, !folder.isEmpty else {
                throw ErrorCondition.settingNotAccepted(key: Self.testDataProperty, value: text,
                                                        accepted: ["<name>=<folder>, comma-separated"])
            }
            return (parts[0], folder)
        }
    }

    // MARK: - Processing

    /// A conversion's failure belongs to the package it converts, named by its folder.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        let folder = thisNode.properties["path"] ?? input?.inputValues[Self.packageFolder]?.keys.min()
        return folder.map { .package(name: Path($0).lastComponent ?? $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {

        // ── which package ─────────────────────────────────────────────────────
        // Named by `path`, in which case the folder manifest and the manifest reader are
        // this node's own wires and arrive a pass later; or wired explicitly.
        guard let folderValue = input.inputValues[Self.packageFolder]?.values.first,
              let jsonValue   = input.inputValues[Self.packageJSON]?.values.first else {
            guard !selfWiringSpecs.isEmpty else {
                throw ErrorCondition.propertyMissing(type: "SwiftFormulaConverter", property: "path",
                                                     alternatives: [Self.packageFolder, Self.packageJSON])
            }
            return try pendingOutput(.inputsWithoutValue(kind: .packageFolderAndManifest,
                                                         paths: thisNode.properties["path"].map { [$0] } ?? []))
        }

        // ── packageFolder ─────────────────────────────────────────────────────
        let manifestJSON = try folderValue.expectValue().resolveAsString()

        guard let folderManifest = try? TypeRegistry.decode(encodedJSON: manifestJSON) as? FolderManifest else {
            return try pendingOutput(.valueUnreadable(form: .folderManifest, port: Self.packageFolder,
                                                      wire: input.inputValues[Self.packageFolder]?.keys.min() ?? ""))
        }

        let rootPackageFolder = folderManifest.baseFolderPath
        // The converted package's tests, when the formula asks for them and the package is
        // not a vendored one converted on its own.
        let buildsTests = includesTests && !isVendored(rootPackageFolder, root: buildRoot(defaultingTo: rootPackageFolder))

        // ── root packageJSON ──────────────────────────────────────────────────
        let jsonEntry = try jsonValue.expectValue()

        var rootManifest: SPMManifest

        do {
            rootManifest = try SPMManifest.decode(try jsonEntry.resolveAsString())
        } catch {
            return try pendingOutput(.manifestUnreadable(path: "\(rootPackageFolder)/Package.swift", reason: "\(error)"))
        }

        // ── already-received external manifests ───────────────────────────────
        // Wire key = resolved input-filesystem path of the external package root. Every
        // target as declared: which of its dependencies and settings hold is decided by the
        // traits the walks below find.
        var declaredManifests: [String: SPMManifest] = [:]

        for (extPath, nodeValue) in input.inputValues[Self.externalPackageJSONs] ?? [:] {

            guard let jsonStr  = try? nodeValue.expectValue().resolveAsString(),
                  let manifest = try? SPMManifest.decode(jsonStr) else {
                continue
            }

            declaredManifests[extPath] = manifest
        }

        // ── every package's traits, from the workspace's roots (SE-0450) ──────
        let traitWalk = walkTraits(roots: try workspaceRoots(packageFolder: rootPackageFolder,
                                                             root: buildRoot(defaultingTo: rootPackageFolder)),
                                   rootPackageFolder: rootPackageFolder,
                                   rootManifest: rootManifest,
                                   manifests: declaredManifests,
                                   buildsTests: buildsTests)

        // ── BFS: discover all transitively needed external packages ───────────
        // Each run reaches one more nesting level; missing manifests are requested
        // via wire specs and the node is re-scheduled when they arrive.
        var bfsQueue: [(path: String, manifest: SPMManifest)] = [(rootPackageFolder, rootManifest)]
        var visitedPaths = Set<String>([rootPackageFolder])
        var specs: [String: GraphSpecNode] = [:]
        // Path -> the repository URL or registry package it stands for, nil when the
        // manifest named the path itself. Only ever read to explain a stall.
        var originOfExpectedPath: [String: PackageOrigin?] = traitWalk.origins
        var bfsIndex = 0

        while bfsIndex < bfsQueue.count {
            let (manifestPath, declared) = bfsQueue[bfsIndex]; bfsIndex += 1
            let manifest = declared.holding(enabledTraits: traitWalk.traits(of: manifestPath))

            // A package converted for itself builds every target, as SwiftPM builds a root
            // package's; one depended on — reached from it, or vendored under the root's
            // Dependencies and converted on its own, as an Xcode project converts each
            // package it links — only what its products reach (`productsToBuild`).
            let isDependedOn = manifestPath != rootPackageFolder
                || isVendored(rootPackageFolder, root: buildRoot(defaultingTo: rootPackageFolder))
            let builtTargets = isDependedOn ? productsToBuild(in: manifest).flatMap(\.targets) : nil
            for dependency in manifest.referencedDependencies(reachedFrom: builtTargets,
                                                              includingTests: buildsTests && !isDependedOn) {
                // A local path is relative to the manifest that declared it, which may
                // itself be a dependency several levels down. A vendored package is under
                // the root's Dependencies folder whoever declared it: one copy per package.
                let extPath = dependency.resolvedPath(declaringPackage: manifestPath,
                                                      root: buildRoot(defaultingTo: rootPackageFolder),
                                                      resolve: resolveRelativePath)
                // Skip dependencies whose resolved path falls outside the virtual
                // inputFileSystem — they are system-level or truly external packages
                // that cannot be read through the build graph.
                guard extPath.hasPrefix(FileSystemName.input + "/") else {
                    continue
                }

                guard !visitedPaths.contains(extPath) else {
                    continue
                }

                visitedPaths.insert(extPath)
                // The root package's folder, not `extPath`: the reader that parses a vendored
                // dependency's manifest is still part of *this* build, so it selects its
                // settings from the config file the consuming project owns.
                specs[extPath] = Self.packageReaderSpec(
                    packageFilePath: "\(extPath)/Package.swift",
                    rootPackageFolder: buildRoot(defaultingTo: rootPackageFolder))
                originOfExpectedPath[extPath] = dependency.origin

                if let extManifest = declaredManifests[extPath] {
                    bfsQueue.append((extPath, extManifest))
                }
            }
        }

        // Of the manifests read, the packages this one reaches, each as its traits have it;
        // the rest of the workspace is read for the traits it asks for and nothing else.
        rootManifest = rootManifest.holding(enabledTraits: traitWalk.traits(of: rootPackageFolder))
        var availableManifests: [String: SPMManifest] = [:]
        for folder in specs.keys.sorted() {
            availableManifests[folder] = declaredManifests[folder]?.holding(enabledTraits: traitWalk.traits(of: folder))
        }

        // ── the lock beside every vendored package (B-06) ────────────────────
        // Asked for alongside the manifests, so the locks arrive while they do.
        let lockCheck = DependencyLockCheck(
            packageFolders: [rootPackageFolder] + Array(specs.keys),
            dependenciesFolder: "\(buildRoot(defaultingTo: rootPackageFolder))/\(Self.dependenciesFolderName)")
        let lockValues = input.inputValues[Self.dependencyLocks] ?? [:]
        var demands = Demands(packageManifests: traitWalk.specs.merging(specs) { _, reached in reached },
                              locks: lockCheck.lockSpecs,
                              contentRoots: lockCheck.contentRootSpecs(locks: lockValues),
                              wholeContentRoots: lockCheck.wholeContentRootSpecs(locks: lockValues),
                              preprocessorConfiguration: Self.preprocessorSettingsSpecs(root: buildRoot(defaultingTo: rootPackageFolder)))
        // A `semel.rust` beside every package, asked for with the manifests (B-172).
        for folder in [rootPackageFolder] + specs.keys.sorted() {
            let declaration = "\(folder)/\(RustCrateDeclaration.fileName)"
            demands.crateDeclarations[declaration] = .staticFile(at: declaration)
        }

        // ── where each target that names no folder keeps its sources (B-143) ──────
        // A package's folder is asked for as soon as its manifest is in, alongside the
        // manifests still on their way.
        var unplacedTargets: [DefaultTargetFolders.Package] = []
        for (packageFolder, manifest) in [(rootPackageFolder, rootManifest)] + availableManifests.sorted(by: { $0.key < $1.key }) {
            let testTargets = packageFolder == rootPackageFolder && buildsTests
                ? manifest.targets.filter { $0.isTest && $0.path == nil }.map(\.name)
                : []
            unplacedTargets.append(DefaultTargetFolders.Package(folder: packageFolder, name: manifest.name,
                                                                targets: manifest.targets.filter(\.needsDefaultFolder).map(\.name),
                                                                testTargets: testTargets))
        }
        let defaultFolders = DefaultTargetFolders(
            packages: unplacedTargets,
            manifests: Dictionary(FolderTreeWalk.manifests(in: input, port: Self.targetFolderParents).map { ($0.key, $0.manifest) },
                                  uniquingKeysWith: { first, _ in first }))
        demands.targetFolderParents = defaultFolders.specs

        // ── wait until every expected manifest has been received ──────────────
        let missing = demands.packageManifests.keys.sorted().filter { declaredManifests[$0] == nil }

        guard missing.isEmpty else {
            demands.awaitedPackageFolders = Dictionary(uniqueKeysWithValues: missing.map { ($0, .folderManifest(at: $0)) })
            return try pendingOutput(several: missing.sorted().map { path in
                                         .engine(.packageNotPresent(path: path, origin: originOfExpectedPath[path] ?? nil),
                                                 subject: .package(name: Path(path).lastComponent ?? path))
                                     },
                                     demands: demands)
        }

        guard defaultFolders.awaited.isEmpty else {
            return try pendingOutput(.inputsWithoutValue(kind: .targetFolderCandidates, paths: defaultFolders.awaited),
                                     demands: demands)
        }
        // Before anything below asks for a target's folder: a folder that is not there is
        // said, not demanded.
        guard defaultFolders.missing.isEmpty else {
            return try pendingOutput(several: defaultFolders.missing.map { missing in
                                         .engine(.targetFolderMissing(package: missing.package, packageFolder: missing.packageFolder,
                                                                      target: missing.target),
                                                 subject: .target(name: missing.target),
                                                 remedy: .missingFolder(tried: missing.tried))
                                     },
                                     demands: demands)
        }
        rootManifest = rootManifest.placingTargets(in: defaultFolders.found[rootPackageFolder] ?? [:])
        for folder in availableManifests.keys.sorted() {
            availableManifests[folder] = availableManifests[folder]?.placingTargets(in: defaultFolders.found[folder] ?? [:])
        }

        // ── the platform, when a setting depends on it (B-55, B-77) ────────
        // Asked for with the target folders, so it arrives while they do.
        let everyManifest = [rootManifest] + availableManifests.sorted(by: { $0.key < $1.key }).map(\.value)
        // A package macro asks too: it is built only in a build for the Mac (B-80).
        // So do the tests, which are built and run for the Mac alone.
        let testTargetNames = buildsTests ? rootManifest.targets.filter(\.isTest).map(\.name) : []
        let asksForPlatform = !testTargetNames.isEmpty || everyManifest.contains { manifest in
            manifest.targets.contains { $0.hasPlatformConditionalSetting || $0.isMacro }
        }
        if asksForPlatform {
            demands.linkerConfiguration = [
                SwiftLinkerConfiguration.settingNamespace: Self.configurationTree(
                    namespace: SwiftLinkerConfiguration.settingNamespace,
                    packageFolder: buildRoot(defaultingTo: rootPackageFolder),
                    literals: [:]),
            ]
        }

        // ── every compilable target's folder, as a tree (B-135) ────────────────
        // A manifest says nothing about a target's language, and nothing about the
        // resources below its folder; the folder's tree says both. The trees are asked for
        // once every manifest is in, so this is one more pass, however deep they are.
        var targetFolderSpecs: [String: GraphSpecNode] = [:]
        for (packageFolder, manifest) in [(rootPackageFolder, rootManifest)] + availableManifests.sorted(by: { $0.key < $1.key }) {
            for target in manifest.targets where target.isCompilable || (packageFolder == rootPackageFolder && testTargetNames.contains(target.name)) {
                let folder = target.folder(in: packageFolder)
                targetFolderSpecs[folder] = .folderTree(at: folder)
            }
        }
        demands.targetFolders = targetFolderSpecs

        // ── each package's semel.rust (B-172) ──────────────────────────────────
        // Asked for with the manifests, and not waited for: one nobody pushed, or not yet
        // here, is a package with no crate, and one that arrives runs the conversion again.
        let declarationValues = input.inputValues[Self.crateDeclarations] ?? [:]
        var crates: [String: RustCrateDeclaration] = [:]
        for path in demands.crateDeclarations.keys.sorted() {
            guard case .value(let hash)? = declarationValues[path] else {
                continue
            }
            let packageFolder = String(path.dropLast(RustCrateDeclaration.fileName.count + 1))
            do {
                let declaration = try RustCrateDeclaration(text: try hash.resolveAsString())
                crates["\(packageFolder)/\(declaration.binaryTarget)"] = declaration
            } catch {
                return try pendingOutput(.manifestUnreadable(path: path, reason: "\(error)"), demands: demands)
            }
        }

        // ── every binary target's .xcframework (B-77) ─────────────────────────
        // Asked for with the target folders, as the trees of the packages that hold them.
        let binaryWalk = try BinaryArtifactWalk(
            packages: [(rootPackageFolder, rootManifest)] + availableManifests.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) },
            trees: FolderTreeWalk.trees(in: input, port: Self.binaryArtifactFolders),
            crates: crates)
        demands.binaryArtifactFolders = binaryWalk.specs

        let targetTrees = FolderTreeWalk.trees(in: input, port: Self.targetFolders)
        let missingFolders = targetFolderSpecs.keys.filter { targetTrees[$0] == nil }.sorted()
        guard missingFolders.isEmpty else {
            return try pendingOutput(.inputsWithoutValue(kind: .targetFolders, paths: missingFolders), demands: demands)
        }
        guard binaryWalk.waiting.isEmpty else {
            return try pendingOutput(.inputsWithoutValue(kind: .binaryArtifactFolders, paths: binaryWalk.waiting),
                                     demands: demands)
        }

        // ── every target folder's subfolders, for the resources a target carries (B-77) ──
        // Read from the trees; a folder that is a resource whole — a catalog, an `.lproj` —
        // is named and not entered. A target at its package's root is its package's tree,
        // and the other targets' folders in it are read as that target's subfolders, as a
        // walk from its folder always reached them.
        var folderManifests: [String: FolderManifest] = [:]
        for (folder, tree) in targetTrees.sorted(by: { $0.key < $1.key }) where targetFolderSpecs[folder] != nil {
            let reached = try tree.folderManifests(at: folder) { subfolder in
                PackageResources.isWalked(folderName: Path(subfolder).lastComponent ?? subfolder)
            }
            folderManifests.merge(reached) { existing, _ in existing }
        }
        rootManifest = rootManifest.excludingManifestFiles(packageFolder: rootPackageFolder,
                                                           listing: folderManifests[rootPackageFolder])
        for folder in availableManifests.keys.sorted() {
            availableManifests[folder] = availableManifests[folder]?.excludingManifestFiles(packageFolder: folder,
                                                                                            listing: folderManifests[folder])
        }

        // The platform is the SDK the product's linker links against, by its own default
        // when the settings name none.
        var platform: String?
        if asksForPlatform {
            guard let settingsValue = input.inputValues[Self.linkerConfiguration]?.values.first,
                  let settingsText = try? settingsValue.expectValue().resolveAsString() else {
                return try pendingOutput(.inputsWithoutValue(kind: .platformSettings,
                                                             paths: [SwiftLinkerConfiguration.settingNamespace]),
                                         demands: demands)
            }
            let settings = [String: String](plainText: settingsText)
            platform = Self.swiftPMPlatformName(forSDK: settings["sdk"] ?? defaultSDKName)
        }

        // ── whether Objective-C's modules are explicit (#276) ─────────────────
        // Asked for with the manifests, on every pass; waited for once the targets' folders
        // say a target compiles Objective-C, and only then. On unless the project says
        // `false`, as the preprocessors read it.
        let clangTarget = { (target: SPMTarget, folder: String, packageFolder: String) -> PackageClangTarget? in
            PackageClangTarget(targetFolder: folder, packageFolder: packageFolder, moduleName: target.moduleName,
                               rules: target.clangRules, manifests: folderManifests)
        }
        let packages = [(rootPackageFolder, rootManifest)] + availableManifests.sorted(by: { $0.key < $1.key }).map { ($0.key, $0.value) }
        let compilesObjectiveC = packages.contains { packageFolder, manifest in
            manifest.targets.contains { clangTarget($0, $0.folder(in: packageFolder), packageFolder)?.hasObjectiveC == true }
        }
        var explicitModules = true
        if compilesObjectiveC {
            let namespace = Self.clangPreprocessorNamespace
            guard case .value(let settingsHash)? = input.inputValues[Self.preprocessorConfiguration]?[namespace] else {
                return try pendingOutput(.inputsWithoutValue(kind: .moduleSettings, paths: [namespace]), demands: demands)
            }
            explicitModules = [String: String](plainText: try settingsHash.resolveAsString())["explicitModules"] != "false"
        }

        // ── every lock compared with its package's content root ───────────────
        // Last of the waits, once every folder has been asked for. A demand is a node, and a
        // path demanded under a vendored package that is not there is a ghost the package's
        // content root folds; were the demands to hang on the lock's outcome, a failing lock
        // would withdraw the ghost that failed it, and the two would alternate without end
        // (B-133). Nothing past this point demands anything, so no outcome here can move the
        // root it reads.
        let unlockedFolders: [String]
        switch try lockCheck.outcome(locks: lockValues,
                                     contentRoots: input.inputValues[Self.dependencyContentRoots] ?? [:],
                                     wholeContentRoots: input.inputValues[Self.dependencyWholeContentRoots] ?? [:]) {
        case .waiting(let folders):
            return try pendingOutput(.inputsWithoutValue(kind: .locks, paths: folders), demands: demands)
        case .failed(let problems):
            return try pendingOutput(several: problems.map(\.document), demands: demands)
        case .passed(let unlocked):
            unlockedFolders = unlocked
        }

        // ── all manifests present — generate formula ──────────────────────────
        // A test bundle is built and run for the Mac alone: `xctest` runs it on the machine
        // that builds, which a bundle for a simulator or a device is not built for.
        let testsBuilt = platform == Self.testPlatform ? testTargetNames : []
        let testData = testsBuilt.isEmpty ? [] : try testDataFolders(root: buildRoot(defaultingTo: rootPackageFolder))
        let callList = testsBuilt.isEmpty ? nil : try testCallList(root: buildRoot(defaultingTo: rootPackageFolder))
        let formula: String
        do {
            formula = try generateFormula(rootManifest: rootManifest,
                                          externalManifests: availableManifests,
                                          rootPackageFolder: rootPackageFolder,
                                          platform: platform,
                                          binaryArtifacts: binaryWalk.locations,
                                          tests: TestBuild(targets: testsBuilt, data: testData, callList: callList),
                                          explicitModules: explicitModules,
                                          clangInfo: clangTarget,
                                          hasSwiftSource: { target, folder in
                                              PackageClangTarget.hasSwiftSource(targetFolder: folder, rules: target.clangRules,
                                                                                manifests: folderManifests)
                                          },
                                          resources: { target, folder in
                                              PackageResources.detect(rules: target.resourceRules, targetFolder: folder,
                                                                      manifests: folderManifests)
                                          })
        } catch let error as SwiftPackageConversionError {
            return try pendingOutput(several: error.documents, demands: demands)
        }
        // Said once the formula is made, not on the passes that wait for it, so a
        // conversion says it once.
        if testsBuilt.count < testTargetNames.count {
            NodeNotice.post("Test targets are built and run for the Mac alone (B-172), and this build is for "
                          + "\(platform ?? "an unknown platform"): \(testTargetNames.joined(separator: ", ")) not built.")
        }
        if !unlockedFolders.isEmpty {
            NodeNotice.post(DependencyLockCheck.notice(unlocked: unlockedFolders))
        }
        if let notice = Self.pluginNotice(manifests: everyManifest) {
            NodeNotice.post(notice)
        }
        if let notice = Self.absentResourceNotice(packages: packages, manifests: folderManifests) {
            NodeNotice.post(notice)
        }
        return .init(
            outputValues: [Self.formulaOutput: .value(try formula.intern()),
                           Self.infoLog: .value("")],
            inputWireSpecs: demands.wireSpecs(selfWiring: selfWiringSpecs))
    }

    /// Everything a pass asks for on the dynamic ports, filled in as the pass gets further.
    /// Every exit carries all of it — a spec left out of an output is unwired — so what a
    /// pass demands follows what has arrived, never which check stopped it.
    private struct Demands {
        var packageManifests:      [String: GraphSpecNode] = [:]
        var locks:                 [String: GraphSpecNode] = [:]
        var contentRoots:          [String: GraphSpecNode] = [:]
        var wholeContentRoots:     [String: GraphSpecNode] = [:]
        var targetFolderParents:   [String: GraphSpecNode] = [:]
        var awaitedPackageFolders: [String: GraphSpecNode] = [:]
        var targetFolders:         [String: GraphSpecNode] = [:]
        var linkerConfiguration:   [String: GraphSpecNode] = [:]
        var preprocessorConfiguration: [String: GraphSpecNode] = [:]
        var binaryArtifactFolders: [String: GraphSpecNode] = [:]
        var crateDeclarations:     [String: GraphSpecNode] = [:]

        /// The specs by port, with the node's own package wires, which a formula naming
        /// the package by `path` stands for.
        func wireSpecs(selfWiring: [String: [String: GraphSpecNode]]) -> [String: [String: GraphSpecNode]] {
            selfWiring.merging([SwiftFormulaConverter.externalPackageJSONs:   packageManifests,
                                SwiftFormulaConverter.dependencyLocks:        locks,
                                SwiftFormulaConverter.dependencyContentRoots: contentRoots,
                                SwiftFormulaConverter.dependencyWholeContentRoots: wholeContentRoots,
                                SwiftFormulaConverter.targetFolderParents:    targetFolderParents,
                                SwiftFormulaConverter.targetFolders:          targetFolders,
                                SwiftFormulaConverter.awaitedPackageFolders:  awaitedPackageFolders,
                                SwiftFormulaConverter.linkerConfiguration:    linkerConfiguration,
                                SwiftFormulaConverter.preprocessorConfiguration: preprocessorConfiguration,
                                SwiftFormulaConverter.binaryArtifactFolders:  binaryArtifactFolders,
                                SwiftFormulaConverter.crateDeclarations:      crateDeclarations]) { _, new in new }
        }
    }

    // Returns a noValue output that still carries the current specs — the node's own
    // package wires included, since a spec left out of any output is unwired — so
    // applySpecs keeps (or creates) the needed wires.
    private func pendingOutput(_ condition: ErrorCondition, demands: Demands = Demands()) throws -> ProcessOutput {
        try pendingOutput(several: [.engine(condition, subject: errorSubject(input: nil))], demands: demands)
    }

    /// The same for several causes at once — three packages not vendored, two locks that
    /// moved — each its own block of the report. Never called with none.
    private func pendingOutput(several documents: [ErrorDocument], demands: Demands = Demands()) throws -> ProcessOutput {
        let document = ErrorDocument.several(documents)
            ?? .engine(.inputsWithoutValue(kind: .packageFolderAndManifest, paths: []), subject: errorSubject(input: nil))
        return .init(outputValues: [Self.formulaOutput: try document.published(),
                                    Self.infoLog: .value("")],
                     inputWireSpecs: demands.wireSpecs(selfWiring: selfWiringSpecs))
    }

    // MARK: - Traits (SE-0450)

    /// The traits every package of the workspace is built with, and the readers of the
    /// manifests the walk read to find them.
    private struct TraitWalk {
        /// The reader of every root and every package walked, but the converted one's, by
        /// folder: the workspace's manifests, which this conversion waits for as it waits
        /// for its own dependencies'.
        var specs: [String: GraphSpecNode] = [:]
        /// What each of those stands for, as the closure walk records it.
        var origins: [String: PackageOrigin?] = [:]
        /// By package folder. Only looked up, never iterated.
        var enabledTraits: [String: Set<String>] = [:]

        /// The traits `folder` is built with; none for a package no walk has reached.
        func traits(of folder: String) -> Set<String> {
            enabledTraits[folder] ?? []
        }
    }

    /// Every package's traits as SwiftPM resolves them for a workspace whose roots are
    /// `roots` (SE-0450). A root gets its default traits. A dependency gets every trait its
    /// dependents ask for — `.defaults` its default traits, a request `.when(traits:)` only
    /// while the dependent has one of those on, and no `traits:` at all the defaults — and
    /// each trait the enabled ones enable in turn. A trait turned on can turn on a
    /// dependency or a request further down, of a package already walked, so the walk is
    /// repeated until no package gains a trait; traits only ever grow, so it ends, and at
    /// the one least set whatever order the packages are met in.
    ///
    /// The result has to be the same in every conversion given the same roots, or a package
    /// two conversions build is defined twice, differently. So what is walked is decided by
    /// the workspace alone: a root's every target, as SwiftPM resolves a root package — but
    /// a vendored root's products, which is what the project uses of it — and of any other
    /// package what its products reach. The one exception is the converted package's tests,
    /// walked when it builds them, as the closure walk does.
    private func walkTraits(roots: [String], rootPackageFolder: String, rootManifest: SPMManifest,
                            manifests: [String: SPMManifest], buildsTests: Bool) -> TraitWalk {
        let buildRootFolder = buildRoot(defaultingTo: rootPackageFolder)
        let rootFolders = Set(roots)
        func manifest(at folder: String) -> SPMManifest? {
            folder == rootPackageFolder ? rootManifest : manifests[folder]
        }
        func readerSpec(_ folder: String) -> GraphSpecNode {
            Self.packageReaderSpec(packageFilePath: "\(folder)/Package.swift", rootPackageFolder: buildRootFolder)
        }

        var walk = TraitWalk()
        for folder in roots where folder != rootPackageFolder {
            walk.specs[folder] = readerSpec(folder)
        }
        for folder in roots {
            walk.enabledTraits[folder] = manifest(at: folder)?.enabledTraits(requested: [SPMTraitRequest.defaultTraitName])
        }

        var grew = true
        while grew {
            grew = false
            var queue = roots
            var visited = rootFolders
            var queueIndex = 0
            while queueIndex < queue.count {
                let folder = queue[queueIndex]
                queueIndex += 1
                guard let declared = manifest(at: folder) else {
                    continue
                }
                let folderTraits = walk.traits(of: folder)
                let holding = declared.holding(enabledTraits: folderTraits)
                let isWorkspaceRoot = rootFolders.contains(folder) && !isVendored(folder, root: buildRootFolder)
                let builtTargets = isWorkspaceRoot ? nil : productsToBuild(in: holding).flatMap(\.targets)
                let dependencies = holding.referencedDependencies(reachedFrom: builtTargets,
                                                                  includingTests: buildsTests && folder == rootPackageFolder)
                for dependency in dependencies {
                    let dependencyFolder = dependency.resolvedPath(declaringPackage: folder, root: buildRootFolder,
                                                                   resolve: resolveRelativePath)
                    guard dependencyFolder.hasPrefix(FileSystemName.input + "/") else {
                        continue
                    }
                    if dependencyFolder != rootPackageFolder, walk.specs[dependencyFolder] == nil {
                        walk.specs[dependencyFolder] = readerSpec(dependencyFolder)
                        walk.origins[dependencyFolder] = dependency.origin
                    }
                    guard let dependencyManifest = manifest(at: dependencyFolder) else {
                        continue
                    }
                    let requested = dependencyManifest.enabledTraits(
                        requested: dependency.requestedTraits(dependentTraits: folderTraits))
                    if !requested.isSubset(of: walk.traits(of: dependencyFolder)) {
                        walk.enabledTraits[dependencyFolder, default: []].formUnion(requested)
                        grew = true
                    }
                    if visited.insert(dependencyFolder).inserted {
                        queue.append(dependencyFolder)
                    }
                }
            }
        }
        return walk
    }

    // MARK: - Resources a target lacks

    /// What the conversion says about the resources manifests declare that their targets'
    /// folders do not hold (`PackageResources.presence`); nil when there are none. SwiftPM
    /// warns and builds the bundle without them, and so does the conversion, rather than
    /// ask for a name nobody pushed.
    private static func absentResourceNotice(packages: [(folder: String, manifest: SPMManifest)],
                                             manifests: [String: FolderManifest]) -> String? {
        var named: [String] = []
        for (packageFolder, manifest) in packages {
            for target in manifest.targets where target.isCompilable {
                let absent = PackageResources.absentDeclared(rules: target.resourceRules,
                                                             targetFolder: target.folder(in: packageFolder),
                                                             manifests: manifests)
                guard !absent.isEmpty else {
                    continue
                }
                named.append("\(target.name) of \(manifest.name): \(absent.joined(separator: ", "))")
            }
        }
        guard !named.isEmpty else {
            return nil
        }
        return "Resources a manifest declares and its target's folder does not hold, left out of the bundle as "
             + "SwiftPM leaves them (B-143): " + named.joined(separator: "; ")
    }

    // MARK: - Plugins

    /// What the conversion says about the build-tool plugins its targets name, which it
    /// does not run; nil when none names one.
    ///
    /// A plugin is a program the package builds and runs during the build — SwiftLint's
    /// runs a downloaded `swiftlint` over the target's sources and writes nothing the build
    /// uses; others generate sources. Running one hermetically wants a design: its
    /// executable built or taken from an `.artifactbundle`, a sandbox with the target's
    /// files and a work folder, and the commands it returns — each a node whose outputs a
    /// compile takes as sources. Until then a target builds without its plugins, and the
    /// conversion names them, rather than dropping them unsaid. A test target's are not
    /// named: a test target is built only when a formula asks (`includesTests`).
    private static func pluginNotice(manifests: [SPMManifest]) -> String? {
        let named = manifests.flatMap { manifest in
            manifest.targets.filter { $0.isCompilable && !$0.pluginUsages.isEmpty }.map { target in
                "\(target.pluginUsages.map(\.description).joined(separator: ", ")) on \(target.name)"
            }
        }
        guard !named.isEmpty else {
            return nil
        }
        return "Build-tool plugins are not run (B-77): \(named.joined(separator: "; ")). "
             + "Each target builds without what its plugins would do."
    }

    // MARK: - Stalls

    /// Explains a stall in terms the user can act on.
    ///
    /// Naming only the paths being waited on is the least useful thing this could say: for a
    /// git dependency that path is a *convention this build system invented*, so a user
    /// seeing `input:/repo/GRDB.swift` has no way to connect it to the `.package(url:)` line
    /// in their manifest, and no hint that nothing is ever going to arrive on its own.
    // MARK: - Binary targets (B-77, B-133)

    /// A binary target's artifact, as its manifest declares it.
    enum BinaryArtifact: Equatable {
        /// `.binaryTarget(url:checksum:)`: a zip SwiftPM downloads, holding an `.xcframework`.
        case remote(url: String, checksum: String?)
        /// `.binaryTarget(path:)`: an `.xcframework` folder or a zip of one, relative to
        /// the package.
        case local(path: String)

        /// Whether the artifact reaches the build through the package's `semel-artifacts`
        /// folder — downloaded, or a zip unzipped — rather than being the folder it names.
        var isVendoredIntoArtifactsFolder: Bool {
            switch self {
            case .remote:             return true
            case .local(let path):    return path.hasSuffix(".zip")
            }
        }
    }

    /// Where a binary target's `.xcframework` is, as the folders that have arrived say.
    enum BinaryArtifactLocation: Equatable {
        /// The `.xcframework` folder, which the slice selector reads.
        case xcframework(String)
        /// Nothing is where the artifact should be: the folder named.
        case missing(String)
        /// Something is there, and it is not an `.xcframework` — an `.artifactbundle`, an
        /// executable for a plugin — or the manifest names something that could not be
        /// one: the path, and what the folder holds when there is a folder.
        case notAnXCFramework(String, contents: [String])
        /// A Rust crate the package's `semel.rust` declares, which cargo builds (B-172).
        case crate(packageFolder: String, RustCrateDeclaration)
    }

    /// The trees every binary target's `.xcframework` is found in, and where each one is once
    /// they have arrived, keyed `<package folder>/<target>`.
    ///
    /// A `path:` `.xcframework` is asked for directly: the manifest names it, as it names a
    /// target's source folder. A downloaded or zipped one is in `semel-artifacts/<Target>`,
    /// where `prepare` put it or did not; the package folder's tree says which, and what is
    /// there, on the pass it arrives (B-135). Nothing is asked for below the package folder,
    /// so nothing asked for under a vendored package is a ghost that package's content root
    /// would fold (B-133).
    private struct BinaryArtifactWalk {
        var specs: [String: GraphSpecNode] = [:]
        /// The folders asked for whose trees have not arrived, sorted.
        var waiting: [String] = []
        var locations: [String: BinaryArtifactLocation] = [:]

        init(packages: [(folder: String, manifest: SPMManifest)], trees: [String: FolderSubtreeManifest],
             crates: [String: RustCrateDeclaration] = [:]) throws {
            var unanswered = Set<String>()
            for (packageFolder, manifest) in packages {
                for target in manifest.targets {
                    guard let artifact = target.binaryArtifact else {
                        continue
                    }
                    let key = "\(packageFolder)/\(target.name)"
                    // A crate a `semel.rust` declares is built, and no artifact is looked for.
                    if let crate = crates[key] {
                        locations[key] = .crate(packageFolder: packageFolder, crate)
                        continue
                    }
                    if case .local(let path) = artifact, !artifact.isVendoredIntoArtifactsFolder {
                        let folder = target.folder(in: packageFolder)
                        guard path.hasSuffix(".xcframework") else {
                            locations[key] = .notAnXCFramework(folder, contents: [])
                            continue
                        }
                        specs[folder] = .folderTree(at: folder)
                        guard let xcframework = trees[folder] else {
                            unanswered.insert(folder)
                            continue
                        }
                        locations[key] = xcframework.entries.contains(where: \.isPinned) ? .xcframework(folder) : .missing(folder)
                        continue
                    }

                    let artifactsFolder = "\(packageFolder)/\(SwiftFormulaConverter.artifactsFolderName)"
                    let targetFolder    = "\(artifactsFolder)/\(target.name)"
                    specs[packageFolder] = .folderTree(at: packageFolder)
                    guard let packageTree = trees[packageFolder] else {
                        unanswered.insert(packageFolder)
                        continue
                    }
                    // Down to the target's folder and no further: what is in it is all
                    // this asks, and the `.xcframework` below it is the slice selector's.
                    let reached = try packageTree.folderManifests(at: packageFolder) { $0 == artifactsFolder || $0 == targetFolder }
                    guard let targetManifest = reached[targetFolder] else {
                        locations[key] = .missing(targetFolder)
                        continue
                    }
                    let held = targetManifest.entries.filter(\.isPinned).map(\.name).sorted()
                    if let xcframework = targetManifest.entries.filter({ $0.isFolder && $0.isPinned && $0.name.hasSuffix(".xcframework") })
                                                               .map(\.name).min() {
                        locations[key] = .xcframework("\(targetFolder)/\(xcframework)")
                    } else if held.isEmpty {
                        locations[key] = .missing(targetFolder)
                    } else {
                        locations[key] = .notAnXCFramework(targetFolder, contents: held)
                    }
                }
            }
            waiting = unanswered.sorted()
        }
    }

    /// A binary target some product reaches whose artifact the conversion cannot use.
    struct UnbuiltBinaryTarget: Equatable {
        let package:       String
        let packageFolder: String
        let target:        String
        let artifact:      BinaryArtifact
        /// Why: nothing where the artifact should be, or not an `.xcframework`.
        let location:      BinaryArtifactLocation
        /// The products of the converted package that reach it, sorted.
        let products:      [String]

        /// The target as a report carries it; nil for one whose artifact is there, which
        /// stops nothing.
        var reported: SemelNodeKit.UnbuiltBinaryTarget? {
            let artifact: SemelNodeKit.UnbuiltBinaryTarget.Artifact
            switch self.artifact {
            case .remote(let url, _):                          artifact = .remote(url: url)
            case .local(let path) where path.hasSuffix(".zip"): artifact = .zip(path: path)
            case .local(let path):                             artifact = .local(path: path)
            }
            let location: SemelNodeKit.UnbuiltBinaryTarget.Location
            switch self.location {
            case .missing(let folder):                       location = .missing(folder: folder)
            case .notAnXCFramework(let path, let contents):  location = .notAnXCFramework(path: path, contents: contents)
            case .xcframework, .crate:                       return nil
            }
            return SemelNodeKit.UnbuiltBinaryTarget(package: package, packageFolder: packageFolder, target: target,
                                                    artifact: artifact, location: location, products: products)
        }
    }

    /// A Swift target whose sources only its build-tool plugins would make.
    struct PluginOnlyTarget: Equatable {
        let package: String
        let target:  String
        /// Its plugins as the notice names them: `SwiftLint (SwiftLintPlugin)`.
        let plugins: [String]
    }

    /// Why a conversion that has every input still makes no formula, by case.
    enum SwiftPackageConversionError: Error, Equatable {
        /// A product reaches a binary target whose artifact is not an `.xcframework` that is
        /// there. The formula could leave it out, but what links the product would then fail
        /// naming a symbol, which explains nothing; so the conversion stops and names the
        /// target instead. A binary target no product reaches is not needed and says nothing.
        ///
        /// What is built is an `.xcframework`, by `url:` or by `path:`, zipped or not (B-77).
        /// What still is not (B-133): an artifact that is anything else — an
        /// `.artifactbundle`, which holds executables for plugins rather than a library.
        case binaryTargetsNotBuilt([UnbuiltBinaryTarget])
        /// A Swift target a product reaches names build-tool plugins and has no `.swift`
        /// file of its own: its sources are what the plugins would generate, and no plugin
        /// is run (B-77). Compiled anyway, it would reach `swiftc` with nothing to compile,
        /// and fail naming no cause; so the conversion names the target and its plugins.
        case sourcesOnlyFromPlugins([PluginOnlyTarget])
        /// A product reaches a package macro in a build for another platform than the Mac
        /// (B-80): the macro would have to be built for the Mac beside everything else, and
        /// built for the platform it is an executable the compiler cannot run.
        case macrosForAnotherPlatform([MacroForAnotherPlatform], platform: String?)

        /// A document per target, each under the target it names.
        var documents: [ErrorDocument] {
            switch self {
            case .macrosForAnotherPlatform(let macros, let platform):
                return macros.map { macro in
                    .engine(.macroForAnotherPlatform(package: macro.package, target: macro.target, platform: platform),
                            subject: .target(name: macro.target))
                }
            case .sourcesOnlyFromPlugins(let targets):
                return targets.map { target in
                    .engine(.sourcesOnlyFromPlugins(package: target.package, target: target.target, plugins: target.plugins),
                            subject: .target(name: target.target))
                }
            case .binaryTargetsNotBuilt(let targets):
                return targets.compactMap { target in
                    target.reported.map { .engine(.binaryTargetNotBuilt(target: $0), subject: .target(name: target.target)) }
                }
            }
        }
    }

    // MARK: - semel.config

    /// The project's config file, beside the root: `semel.config`, its choices.
    static let configFileName = "semel.config"
    /// The machine's, beside it: the tools and SDK, written by `semel-clang` or
    /// `semel-swift prepare` and laid under the project's (B-109).
    static let machineConfigFileName = MachineFileWriter.fileName
    /// The folder under the root where `semel-swift` puts every checkout.
    static let dependenciesFolderName = "Dependencies"

    /// The settings a package is configured by: the project's `semel.config` laid over the
    /// machine's `semel.machine.config`, both beside the root, and this namespace's slice
    /// selected out of the two.
    ///
    /// Named in the spec rather than looked up, so the wires exist before the files do — an
    /// absent file is a ghost, and pushing it later fills the wire and rebuilds what depends on
    /// it without a rescan.
    static func configSelector(namespace: String, packageFolder: String) -> String {
        let settings = "ConfigMerger(base: ['machine': StaticFile(path: '\(packageFolder)/\(machineConfigFileName)').output], "
                     + "override: ['project': StaticFile(path: '\(packageFolder)/\(configFileName)').output]).output"
        return "ConfigFilter(prefix: '\(namespace)', input: ['config': \(settings)]).output"
    }

    /// Renders the selector for `namespace` with `literals` laid over it: a `ConfigMerger`
    /// whose `base` is the selector and whose `override` is a `SettingsLiteral` (B-120), or
    /// the selector alone when there are no literals.
    ///
    /// The literals win over the file: they are manifest-derived — `moduleName`, `linkage`
    /// and the like — so they describe what the target *is*, and a config file must not be
    /// able to override identity through the settings it supplies.
    ///
    /// Sorted, because these become a formula string that becomes a node's graphSpec — and
    /// Dictionary iteration order is seeded per process, so an unsorted render would give
    /// the same package a different node identity on every run.
    static func configurationExpression(namespace: String,
                                        packageFolder: String,
                                        literals: [String: String]) -> String {
        let selector = configSelector(namespace: namespace, packageFolder: packageFolder)
        guard !literals.isEmpty else {
            return selector
        }
        let rendered = literals.sorted { $0.key < $1.key }
                               .map { "\($0.key): '\($0.value)'" }
                               .joined(separator: ", ")
        return "ConfigMerger(base: ['\(SettingsNodes.literalsBaseWire)': \(selector)], "
             + "override: ['\(SettingsNodes.literalsOverrideWire)': SettingsLiteral(\(rendered)).output]).output"
    }

    /// Spec string for a `SwiftPackageReader` that reads the
    /// `Package.swift` at `packageFilePath` in the input filesystem.
    ///
    /// The reader is a tool like any other: it shells out to `swift package dump-package`
    /// and so needs a `toolDescriptor` telling it which toolchain to run. Nothing defaults,
    /// so a reader wired to an empty `SettingsLiteral()` fails before any target is compiled —
    /// which is why the selector belongs here rather than only on the compiler and linker.
    ///
    /// `rootPackageFolder` is where the config file is read from, and it is not always the
    /// folder holding `packageFilePath`: configuration is a property of the build, not of the
    /// package being read, and a consuming project cannot write a config file inside a
    /// vendored dependency it does not own.
    ///
    /// The reader takes the package's folder too: which `Package@swift-<version>.swift`
    /// files sit beside `Package.swift` is in its listing, and which of them SwiftPM reads
    /// is the tool's to decide (`SwiftPackageReader.isVersionSpecificManifest`). The folder
    /// is the one the converter waits for when the package has not arrived, one node.
    static func packageReaderSpec(packageFilePath: String,
                                  rootPackageFolder: String) -> GraphSpecNode {
        let packageFolder = Path(packageFilePath).deletingLastComponent.map { $0.string } ?? packageFilePath
        return GraphSpecNode(SwiftPackageReader.self, inputs: [
            SwiftPackageReader.configuration: ["config": configurationTree(namespace: SwiftPackageReaderConfiguration.settingNamespace,
                                                                          packageFolder: rootPackageFolder,
                                                                          literals: [:])],
            SwiftPackageReader.packageFile:   [packageFilePath: .staticFile(at: packageFilePath)],
            SwiftPackageReader.packageFolder: [packageFolder: .folderManifest(at: packageFolder)],
        ]).port(SwiftPackageReader.packageJSON)
    }

    /// The tree `configurationExpression` renders, for a demand the converter itself
    /// makes rather than a formula it emits (B-115): the namespace's slice of the
    /// project's config laid over the machine's, with `literals` over that.
    /// What `preprocessorConfiguration` asks for: the clang preprocessor's slice of the root's
    /// two files, the node a package's preprocessors select from too, by its namespace.
    static func preprocessorSettingsSpecs(root: String) -> [String: GraphSpecNode] {
        [clangPreprocessorNamespace: configurationTree(namespace: clangPreprocessorNamespace, packageFolder: root, literals: [:])]
    }

    static func configurationTree(namespace: String, packageFolder: String, literals: [String: String]) -> GraphSpecNode {
        let settings = GraphSpecNode.configMerger(
            base:     ["machine": .staticFile(at: "\(packageFolder)/\(machineConfigFileName)")],
            override: ["project": .staticFile(at: "\(packageFolder)/\(configFileName)")])
        return .literals(literals, over: .configFilter(prefix: namespace, input: ["config": settings]))
    }

    // MARK: - SPM JSON model

    private struct SPMManifest: Decodable {
        let name: String
        /// Every target as declared, each with all its trait-conditional dependencies and
        /// settings until `holding(enabledTraits:)` keeps the ones a build's traits hold.
        var targets: [SPMTarget]
        /// The traits each declared trait enables in turn, by name, `default` among them for
        /// `.default(enabledTraits:)`. Only ever looked up, never iterated.
        let impliedTraits: [String: [String]]
        let products: [SPMProduct]
        /// Package dependencies as local paths relative to this manifest, each carrying
        /// enough of where it came from to explain itself when nothing is at that path.
        let packageDependencies: [SPMPackageDependency]
        /// The language mode a target of this package compiles in when it declares none
        /// (B-77), as SwiftPM decides it: the highest of the manifest's
        /// `swiftLanguageModes` this compiler has, or else the tools version's own — 6 from
        /// `swift-tools-version:6.0`, 5 from 5.x. nil when neither says, which passes no
        /// `-swift-version` and leaves swiftc its default.
        let languageMode: String?
        /// `defaultLocalization:`, the language a resource bundle of the package is developed
        /// in; nil when the manifest names none.
        let defaultLocalization: String?

        /// The manifest with each target that names no folder given the one found for it,
        /// relative to the package, by target name (`DefaultTargetFolders`).
        func placingTargets(in folders: [String: String]) -> SPMManifest {
            var placed = self
            for index in placed.targets.indices where placed.targets[index].path == nil {
                placed.targets[index].path = folders[placed.targets[index].name]
            }
            return placed
        }

        /// The manifest with the package's own manifest files excluded from every target
        /// whose folder is the package's (`path: "."`, Backyard Birds' three packages), as
        /// SwiftPM leaves `Package.swift` and every `Package@swift-….swift` beside it out of
        /// a target's sources. Read from the folder's listing, so a version-specific manifest
        /// is excluded by the name it has; a target in a folder of its own is left alone,
        /// since only the package's folder holds a manifest.
        func excludingManifestFiles(packageFolder: String, listing: FolderManifest?) -> SPMManifest {
            let manifestFiles = (listing?.entries ?? [])
                .filter { !$0.isFolder && SwiftFormulaConverter.isManifestFileName($0.name) }
                .map(\.name)
                .sorted()
            guard !manifestFiles.isEmpty else {
                return self
            }
            var excluding = self
            for index in excluding.targets.indices where excluding.targets[index].folder(in: packageFolder) == packageFolder {
                let exclude = excluding.targets[index].exclude
                excluding.targets[index].exclude = exclude + manifestFiles.filter { !exclude.contains($0) }
            }
            return excluding
        }

        enum CodingKeys: String, CodingKey {
            case name, targets, products, dependencies, toolsVersion, swiftLanguageVersions, traits, defaultLocalization
        }

        /// `{"_version": "6.2.0"}`.
        private struct ToolsVersion: Decodable {
            let version: String

            enum CodingKeys: String, CodingKey { case version = "_version" }
        }

        /// One entry of the manifest's `traits`: `{"name": "SQLCipher", "enabledTraits": []}`,
        /// and `{"name": "default", "enabledTraits": ["SystemSQLite"]}` for `.default(…)`.
        private struct Trait: Decodable {
            let name: String
            let enabledTraits: [String]?
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self,      forKey: .name)
            let declared = (try? container.decodeIfPresent([Trait].self, forKey: .traits)) ?? []
            impliedTraits = Dictionary(declared.map { ($0.name, $0.enabledTraits ?? []) },
                                       uniquingKeysWith: { first, _ in first })
            targets = try container.decode([SPMTarget].self, forKey: .targets)
            products = try container.decode([SPMProduct].self, forKey: .products)
            let rawDeps = (try? container.decode([AnySPMDependency].self, forKey: .dependencies)) ?? []
            packageDependencies = rawDeps.flatMap { $0.dependencies }
            let toolsVersion = try? container.decode(ToolsVersion.self, forKey: .toolsVersion)
            let declaredModes = (try? container.decodeIfPresent([String].self, forKey: .swiftLanguageVersions)) ?? nil
            languageMode = SwiftFormulaConverter.packageLanguageMode(toolsVersion: toolsVersion?.version,
                                                                     declaredModes: declaredModes)
            defaultLocalization = (try? container.decodeIfPresent(String.self, forKey: .defaultLocalization)) ?? nil
        }

        static func decode(_ json: String) throws -> SPMManifest {
            try JSONDecoder().decode(SPMManifest.self, from: Data(json.utf8))
        }

        /// The traits a request for `requested` enables in this package: each trait named,
        /// `default` standing for the package's default traits, and every trait those enable
        /// in turn (SE-0450). `default` itself is not a trait and is never among them.
        func enabledTraits(requested: [String]) -> Set<String> {
            var enabled = Set<String>()
            var pending = requested
            while let trait = pending.popLast() {
                guard trait != SPMTraitRequest.defaultTraitName else {
                    pending += impliedTraits[trait] ?? []
                    continue
                }
                guard enabled.insert(trait).inserted else {
                    continue
                }
                pending += impliedTraits[trait] ?? []
            }
            return enabled
        }

        /// The manifest as a build with `enabledTraits` reads it: each target with only the
        /// dependencies and settings those traits hold, and the traits as its compilation
        /// conditions (`SPMTarget.holding(enabledTraits:)`). A package only a dropped
        /// dependency names is neither waited for nor linked: SQLite.swift's CSQLite and
        /// SQLCipher.swift, behind traits nobody asks for, are packages SwiftPM never fetches.
        func holding(enabledTraits: Set<String>) -> SPMManifest {
            var holding = self
            holding.targets = targets.map { $0.holding(enabledTraits: enabledTraits) }
            return holding
        }

        /// The package dependencies some target actually uses — what SwiftPM itself checks
        /// out. A dependency declared for a plugin or for documentation (swift-markdown
        /// names swift-docc-plugin) is used by no target, SwiftPM never fetches it, and a
        /// build waiting for it would wait forever.
        ///
        /// A `product` dependency names its package. A `byName` dependency that is not a
        /// local target names the package dependency of that name, as SwiftPM's own
        /// resolution reads it (`nameForTargetDependencyResolutionOnly`): CodeEditSourceEditor's
        /// `"CodeEditTextView"` is its `CodeEditTextView.git` dependency, and its
        /// test-only swift-custom-dump, which Xcode never fetches, is not waited for. One
        /// naming no dependency could be a product of any, so then every dependency is
        /// followed: waiting for one too many is a stall the user can see; dropping one
        /// that was needed is a compile failure that explains nothing. One behind a trait
        /// the build does not enable is not here to follow (`holding(enabledTraits:)`).
        ///
        /// A test target never counts: what only it uses — RevenueCat's Nimble — is not
        /// fetched by a consumer's resolution either. Of a package depended on, only the
        /// targets reached from `builtTargets` count — what the products it emits hold, and
        /// their local dependencies — as in SwiftPM's resolution for a consumer: Firebase's
        /// `SharedTestUtilities` and `RemoteConfigFakeConsoleObjC` are regular targets that
        /// use OCMock, and an app linking Crashlytics never has it fetched. Nil counts every
        /// other target, as for a package converted for itself.
        ///
        /// Unless the package's tests are built (`includingTests`): then its test targets
        /// count as SwiftPM's resolution for the root package counts them.
        func referencedDependencies(reachedFrom builtTargets: [String]?, includingTests: Bool = false) -> [SPMPackageDependency] {
            let localTargets = Set(targets.map(\.name))
            var referenced   = Set<String>()
            let reached      = builtTargets.map(targetsReached(from:)) ?? localTargets
            for target in targets where (!target.isTest || includingTests) && reached.contains(target.name) {
                for dependency in target.dependencies {
                    if let package = dependency.packageName {
                        referenced.insert(package.lowercased())
                    } else if dependency.isByName, let name = dependency.targetName, !localTargets.contains(name) {
                        guard let named = packageDependencies.first(where: { $0.isNamed(name) }) else {
                            return packageDependencies
                        }
                        referenced.insert(named.identity.lowercased())
                    }
                }
            }
            return packageDependencies.filter { referenced.contains($0.identity.lowercased()) }
        }

        /// `builtTargets` and every local target they depend on, through `target` and
        /// `byName` dependencies alike.
        func targetsReached(from builtTargets: [String]) -> Set<String> {
            let targetsByName = Dictionary(targets.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            var reached = Set<String>()
            var pending = builtTargets
            while let name = pending.popLast() {
                guard let target = targetsByName[name], reached.insert(name).inserted else {
                    continue
                }
                pending += target.dependencies.compactMap { dependency in
                    dependency.packageName == nil ? dependency.targetName : nil
                }
            }
            return reached
        }
    }

    // Decodes one element of the top-level "dependencies" array down to local paths.
    //
    // fileSystem entries carry their path directly, resolved against the manifest that
    // declared it.  sourceControl entries name a git URL and registry entries a
    // `scope.name` identity, neither of which this build system ever fetches — every input
    // must come through the graph — so the package is expected to be *vendored* into the
    // input filesystem under the root package's `Dependencies` folder, whatever package
    // named it: "<root>/Dependencies/<RepositoryName>" for a git URL,
    // "<root>/Dependencies/<identity>" for a registry package. Flat, because SwiftPM
    // guarantees one identity per package graph, and it is where `semel-swift` copies
    // SwiftPM's own checkouts (docs/superpowers/specs/2026-09-12-semel-swift-design.md).
    // A registry identity keeps its case ("mona.LinkedList"), unlike a git identity, so
    // it can name a directory directly.
    //
    // What *is* checked is that the copy has not moved since it was vendored: the lock
    // beside it records the folder's content root, and a copy folding to anything else
    // stops the build (B-06, `DependencyLockCheck`).
    //
    // What is not checked, by decision, is the requirement: a manifest asking for
    // `from: "7.11.1"` builds against whatever `Dependencies/<identity>` holds. Which
    // version a copy should be is a package manager's question, and the package manager
    // here is `semel-swift prepare`, which runs SwiftPM's resolution outside the engine
    // and writes the copies and their locks. The engine builds the files it was pushed;
    // the lock records the version `prepare` chose so that a person, and `prepare`, can
    // tell when a pin has moved (B-138).
    private struct AnySPMDependency: Decodable {
        let dependencies: [SPMPackageDependency]

        enum CodingKeys: String, CodingKey { case fileSystem, sourceControl, registry }

        init(from decoder: Decoder) throws {
            let container     = try decoder.container(keyedBy: CodingKeys.self)
            let fileSystem    = (try? container.decode([SPMFileSystemDependency].self,    forKey: .fileSystem))    ?? []
            let sourceControl = (try? container.decode([SPMSourceControlDependency].self, forKey: .sourceControl)) ?? []
            let registry      = (try? container.decode([SPMRegistryDependency].self,      forKey: .registry))      ?? []

            dependencies =
                fileSystem.map { local in
                    SPMPackageDependency(source: .local(identity: local.identity, path: local.path),
                                         traitRequests: local.traits ?? SPMTraitRequest.defaults)
                } +
                sourceControl.compactMap { control in
                    control.repositoryName.map { name in
                        SPMPackageDependency(source: .vendored(identity: control.identity ?? name, name: name,
                                                               origin: .repository(location: control.repositoryURL ?? name)),
                                             traitRequests: control.traits ?? SPMTraitRequest.defaults)
                    }
                } +
                registry.map { package in
                    SPMPackageDependency(source: .vendored(identity: package.identity, name: package.identity,
                                                           origin: .registry(identity: package.identity)),
                                         traitRequests: package.traits ?? SPMTraitRequest.defaults)
                }
        }
    }

    /// One package dependency: where its sources are, and the traits the declaring package
    /// asks it for.
    private struct SPMPackageDependency {
        /// Where a package dependency's sources are. A `local` one states its path in the
        /// manifest, relative to the declaring package. A `vendored` one is a git or registry
        /// package that `semel-swift` placed under the root's `Dependencies` folder; `origin`
        /// names the repository URL or registry package the folder stands for — which is
        /// exactly what a user needs told when nothing is at that path. `identity` is what a
        /// target's `.product(name:package:)` names it by.
        enum Source {
            case local(identity: String, path: String)
            case vendored(identity: String, name: String, origin: PackageOrigin)
        }

        let source: Source
        /// `.package(…, traits:)`, in manifest order; a dependency that names none asks for
        /// the defaults (`SPMTraitRequest.defaults`).
        let traitRequests: [SPMTraitRequest]

        /// The dependency's folder in the input file system.
        func resolvedPath(declaringPackage: String, root: String, resolve: (String, String) -> String) -> String {
            switch source {
            case .local(_, let path):
                return resolve(path, declaringPackage)
            case .vendored(_, let name, _):
                return "\(root)/\(SwiftFormulaConverter.dependenciesFolderName)/\(name)"
            }
        }

        var identity: String {
            switch source {
            case .local(let identity, _):       return identity
            case .vendored(let identity, _, _): return identity
            }
        }

        var origin: PackageOrigin? {
            if case .vendored(_, _, let origin) = source { return origin }
            return nil
        }

        /// Whether a target's `byName` dependency names this package: by its identity, or
        /// by the repository's name, ignoring case as identities do.
        func isNamed(_ dependencyName: String) -> Bool {
            let lowercased = dependencyName.lowercased()
            switch source {
            case .local(let identity, _):
                return identity.lowercased() == lowercased
            case .vendored(let identity, let name, _):
                return identity.lowercased() == lowercased || name.lowercased() == lowercased
            }
        }

        /// The traits the declaring package asks for, built with `dependentTraits`: each
        /// request whose `.when(traits:)` holds, by name, `default` among them when asked.
        func requestedTraits(dependentTraits: Set<String>) -> [String] {
            traitRequests.filter { SwiftFormulaConverter.holds(traits: $0.condition, enabled: dependentTraits) }.map(\.name)
        }
    }

    /// One entry of a package dependency's `traits` as `dump-package` emits it (SE-0450):
    /// `{"name": "default"}` for `.defaults`, and `{"name": "FTS5", "condition": {"traits":
    /// ["Search"]}}` for a trait asked for only while the declaring package's own `Search`
    /// is on.
    private struct SPMTraitRequest: Decodable, Equatable {
        let name: String
        /// The declaring package's traits any one of which makes the request count; nil
        /// when it always counts.
        let condition: [String]?

        /// The name `dump-package` gives a manifest's `.default(enabledTraits:)`, and a
        /// request's `.defaults`.
        static let defaultTraitName = "default"

        /// What a dependency that names no traits asks for: its defaults, as in SwiftPM.
        static let defaults = [SPMTraitRequest(name: defaultTraitName, condition: nil)]

        enum CodingKeys: String, CodingKey { case name, condition }

        private struct Condition: Decodable {
            let traits: [String]?
        }

        init(name: String, condition: [String]?) {
            self.name      = name
            self.condition = condition
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name      = try container.decode(String.self, forKey: .name)
            condition = try container.decodeIfPresent(Condition.self, forKey: .condition)?.traits
        }
    }

    private struct SPMRegistryDependency: Decodable {
        let identity: String
        /// nil when the entry has no `traits`, which asks for the defaults.
        let traits: [SPMTraitRequest]?
    }

    private struct SPMFileSystemDependency: Decodable {
        let identity: String
        let path: String
        /// nil when the entry has no `traits`, which asks for the defaults.
        let traits: [SPMTraitRequest]?
    }

    private struct SPMSourceControlDependency: Decodable {
        /// SwiftPM's identity for the package — the lowercased repository name — which is
        /// what a target's product dependency names it by.
        let identity: String?
        /// nil when the location is not a remote URL, or the URL names nothing usable.
        let repositoryName: String?
        /// Kept verbatim so a stalled build can name what it is waiting for.
        let repositoryURL: String?
        /// nil when the entry has no `traits`, which asks for the defaults.
        let traits: [SPMTraitRequest]?

        private struct Location: Decodable {
            struct Remote: Decodable { let urlString: String }
            let remote: [Remote]?
        }

        enum CodingKeys: String, CodingKey { case location, identity, traits }

        init(from decoder: Decoder) throws {
            let container  = try decoder.container(keyedBy: CodingKeys.self)
            let url        = (try? container.decode(Location.self, forKey: .location))?.remote?.first?.urlString
            identity       = try? container.decode(String.self, forKey: .identity)
            repositoryURL  = url
            repositoryName = url.flatMap { Self.directoryName(forRepositoryURL: $0) }
            traits         = try container.decodeIfPresent([SPMTraitRequest].self, forKey: .traits)
        }

        /// "https://github.com/groue/GRDB.swift.git" -> "GRDB.swift": the name
        /// `semel-swift prepare` vendors it under, by the one rule both read.
        static func directoryName(forRepositoryURL urlString: String) -> String? {
            DependencyLock.folderName(forRepositoryURL: urlString)
        }
    }

    private struct SPMTarget: Decodable {
        let name: String
        let type: String?
        var path: String?
        var dependencies: [SPMTargetDependency]
        /// Explicit `sources:` list, relative to the target's path.  Empty means the whole
        /// directory, which is the usual case.
        let sources: [String]
        /// `exclude:` list, relative to the target's path, with the package's manifest
        /// files for a target at the package's root (`SPMManifest.excludingManifestFiles`).
        var exclude: [String]
        /// The target's `swiftSettings` a compile carries, in manifest order, each with the
        /// platforms it is conditional on (B-77): upcoming and experimental features,
        /// `.define`, `.unsafeFlags` and `.swiftLanguageMode`. Decided for the platform being
        /// built by `swiftCompilerSettings(platform:)`, as `linkerSettings` are.
        var swiftSettings: [SPMSwiftSetting]
        /// `publicHeadersPath:`, relative to the target's path; nil means SwiftPM's `include`.
        let publicHeadersPath: String?
        /// The target's unconditional `.define` settings from `cSettings` and `cxxSettings`,
        /// as written — `FOO`, `BAR=2` — in manifest order. SwiftPM applies both lists to
        /// every file of a C target, whatever its language, so they are read as one.
        ///
        /// A conditional one — `.when(platforms: [.windows])`, swift-cmark's only kind, or
        /// `.when(configuration: .debug)` — is not carried: whether it holds depends on the
        /// platform and configuration being built, and only a linker setting is decided for
        /// the platform yet (`linkerSettings`).
        let cDefines: [String]
        /// The target's unconditional `.headerSearchPath` settings from `cSettings` and
        /// `cxxSettings`, relative to its folder, in manifest order; conditional ones are
        /// not carried, for the reason conditional defines are not.
        let cHeaderSearchPaths: [String]
        /// The target's `.linkedFramework` and `.linkedLibrary` settings, in manifest order,
        /// with the platforms each is conditional on (B-55). A Swift target's count as a C
        /// target's do: SwiftPM links them into every product that reaches the target.
        var linkerSettings: [SPMLinkerSetting]
        /// Non-decoded. Set only on synthetic targets created for external packages.
        var overridePackageFolder: String?
        /// Non-decoded. What the target's folder tree said, once it arrived: nil means Swift.
        var clangInfo: PackageClangTarget?

        /// Non-decoded. Whether the target's folder tree holds a `.swift` file its
        /// `sources:` and `exclude:` keep, once it arrived. A Swift target without one has
        /// nothing to compile but what a plugin would generate (`pluginOnlyTargets`).
        var hasSwiftSource = true

        /// Non-decoded. The resources the target's folder holds, by the manifest's rules
        /// and SwiftPM's types, once the folder tree has been walked (B-77).
        var resources: [PackageResource] = []

        /// Non-decoded. The name of the package the target belongs to, for its bundle.
        var packageName: String?

        /// Non-decoded. The `defaultLocalization` of the package the target belongs to,
        /// which its resource bundle is developed in.
        var packageDefaultLocalization: String?

        /// Non-decoded. The language mode of the package the target belongs to, which the
        /// target compiles in unless it declares its own (`SPMManifest.languageMode`).
        var packageLanguageMode: String?

        /// The manifest's `resources:` rules, relative to the target folder.
        let declaredResources: [SPMResource]

        /// `FoodTruckKit_FoodTruckKit`: the bundle a target's resources are built into.
        var resourceBundleName: String {
            FormulaIdentifier.resourceBundleName(package: packageName ?? "", target: name)
        }

        /// What the resource reading needs of the manifest, without the manifest's types.
        var resourceRules: PackageResources.Rules {
            .init(declared: declaredResources.map { .init(path: $0.path, isCopy: $0.rule == .copy) },
                  sources: sources, exclude: exclude)
        }

        /// What reading the target as a C target needs of the manifest.
        var clangRules: PackageClangTarget.Rules {
            .init(sources: sources, exclude: sourceExclusions, publicHeadersPath: publicHeadersPath,
                  headerSearchPaths: cHeaderSearchPaths)
        }

        /// What the target's compiles leave out: its `exclude:` and, as SwiftPM does, every
        /// path its `resources:` declare. A declared resource is never a source whatever its
        /// type, so a copied folder of `.swift` files is data the target ships, not code it
        /// compiles.
        var sourceExclusions: [String] {
            exclude + declaredResources.map(\.path).filter { !exclude.contains($0) }
        }

        var isClangTarget: Bool { clangInfo != nil }

        /// Whether the target's resources hold an asset catalog, all of which one
        /// `assets<Target>()` compiles.
        var hasAssetCatalog: Bool { resources.contains { $0.kind == .assetCatalog } }

        /// Whether a linker or Swift setting holds on some platforms only, so the conversion
        /// has to know which platform is being built.
        var hasPlatformConditionalSetting: Bool {
            linkerSettings.contains { $0.platforms != nil } || swiftSettings.contains { $0.platforms != nil }
                || dependencies.contains { $0.platforms != nil }
        }

        /// Non-decoded. The traits its package is built with, sorted: each a compilation
        /// condition of the target's Swift, after its own `.define`s, as SwiftPM adds them to
        /// `SWIFT_ACTIVE_COMPILATION_CONDITIONS` — so `#if FTS5` compiles in. SwiftPM gives
        /// them to no C-family compile.
        var enabledTraits: [String] = []

        /// The target with only the dependencies and settings `enabledTraits` hold:
        /// one `.when(traits:)` holds when any trait it names is enabled, as in SwiftPM
        /// (`SPMManifest.holding(enabledTraits:)`).
        func holding(enabledTraits: Set<String>) -> SPMTarget {
            var holding = self
            holding.dependencies   = dependencies.filter   { SwiftFormulaConverter.holds(traits: $0.traits, enabled: enabledTraits) }
            holding.swiftSettings  = swiftSettings.filter  { SwiftFormulaConverter.holds(traits: $0.traits, enabled: enabledTraits) }
            holding.linkerSettings = linkerSettings.filter { SwiftFormulaConverter.holds(traits: $0.traits, enabled: enabledTraits) }
            holding.enabledTraits  = enabledTraits.sorted()
            return holding
        }

        /// What compiling this target's Swift takes from its `swiftSettings` on `platform`,
        /// SwiftPM's name for it — nil when no setting is conditional on one, when only the
        /// unconditional ones hold. The last language mode that holds wins, as the last
        /// `-swift-version` does on SwiftPM's command line.
        func swiftCompilerSettings(platform: String?) -> SwiftCompilerSettings {
            var compilerSettings = SwiftCompilerSettings()
            for setting in swiftSettings where SwiftFormulaConverter.holds(platforms: setting.platforms, on: platform) {
                switch setting.item {
                case .upcomingFeature(let feature):
                    compilerSettings.upcomingFeatures.append(feature)
                case .experimentalFeature(let feature):
                    compilerSettings.experimentalFeatures.append(feature)
                case .define(let name):
                    compilerSettings.defines.append(name)
                case .unsafeFlags(let flags):
                    compilerSettings.unsafeFlags += flags
                case .languageMode(let mode):
                    compilerSettings.languageMode = mode
                case .defaultIsolation(let isolation):
                    compilerSettings.defaultIsolation = isolation
                }
            }
            return compilerSettings
        }

        /// What linking this target's objects needs on `platform` — SwiftPM's name for
        /// it, nil when no setting is conditional on one: the frameworks and libraries
        /// whose condition holds, and the C++ runtime when its sources hold C++.
        func linkRequirements(platform: String?) -> LinkRequirements {
            let holding = linkerSettings.filter { SwiftFormulaConverter.holds(platforms: $0.platforms, on: platform) }
            return LinkRequirements(frameworks: holding.compactMap(\.frameworkName),
                                    libraries:  holding.compactMap(\.libraryName),
                                    cxxRuntime: clangInfo?.compilesCxx ?? false)
        }

        /// Whether a build compiles this target at all: not a test, a system library, a
        /// plugin or a binary target. A macro is compiled, and linked as the executable its
        /// users' compiles load (B-80).
        var isCompilable: Bool {
            !isSystemLibrary && !isBinary && !["test", "plugin"].contains(type ?? "")
        }

        /// A `.testTarget`: built only when a formula asks for the package's tests
        /// (`SwiftFormulaConverter.includesTests`), into a test bundle rather than a product.
        var isTest: Bool { type == "test" }

        /// A `.macro` target: compiled and linked for the machine that builds, and run by
        /// the compiler of every target that reaches it rather than linked into any (B-80).
        var isMacro: Bool { type == "macro" }

        /// An `.executableTarget`: its own `main`, linked into its product and, as a
        /// dependency, into a test bundle only (`dependencyTargets(named:from:lookupAll:)`).
        var isExecutable: Bool { type == "executable" }

        /// A `.binaryTarget`: an artifact built elsewhere, with nothing here to compile and
        /// no source folder to ask for — a remote one has no folder in the package at all.
        var isBinary: Bool { type == "binary" }

        /// What a binary target's artifact is, as the manifest declares it: downloaded by
        /// `url:` and checked against `checksum:`, or at `path:` in the package.
        var binaryArtifact: BinaryArtifact? {
            guard isBinary else {
                return nil
            }
            if let url {
                return .remote(url: url, checksum: checksum)
            }
            return .local(path: sourcesRelativePath)
        }

        /// A remote binary target's `url:` and `checksum:`; nil for every other target.
        let url: String?
        let checksum: String?

        /// The plugins the target names in `plugins:` — SwiftLint, on CodeEdit's packages.
        /// None is run (`SwiftFormulaConverter.pluginNotice`).
        let pluginUsages: [SPMPluginUsage]

        enum CodingKeys: String, CodingKey {
            case name, type, path, dependencies, sources, exclude, settings, resources, publicHeadersPath, url, checksum
            case pluginUsages
        }

        /// One entry of a target's `resources` as `dump-package` emits it:
        /// `{"path": "Resources", "rule": {"process": {}}}`; a rule the reader does not
        /// know is read as `process`, the common one.
        struct SPMResource: Decodable, Equatable {
            enum Rule: Equatable {
                case process
                case copy
            }

            let path: String
            let rule: Rule

            enum CodingKeys: String, CodingKey { case path, rule }

            init(path: String, rule: Rule) {
                self.path = path
                self.rule = rule
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                path = try container.decode(String.self, forKey: .path)
                let ruleObject = (try? container.decode([String: [String: String]].self, forKey: .rule)) ?? [:]
                rule = ruleObject["copy"] != nil ? .copy : .process
            }
        }

        /// One entry of a target's `settings` as `dump-package` emits it:
        /// `{"kind": {"swiftLanguageMode": {"_0": "6"}}, "tool": "swift"}`, with a
        /// `condition` object beside them when it is `.when(…)`. A kind's payload is a
        /// string, a list (`unsafeFlags`) or nothing (`strictMemorySafety`); a kind no
        /// accessor below names is not carried.
        private struct SPMSetting: Decodable {
            let kind: [String: Payload]?
            let tool: String?
            let isConditional: Bool
            /// `.when(platforms:)`, as `dump-package` names them (`macos`, `ios`); empty when
            /// the setting names none, which is every platform.
            let platformNames: [String]
            /// `.when(configuration:)`: `debug` or `release`; nil when it names none.
            let configuration: String?
            /// `.when(traits:)`; nil when it names none.
            let traits: [String]?

            enum CodingKeys: String, CodingKey { case kind, tool, condition }

            /// `{"platformNames": ["ios"], "config": "debug", "traits": ["SQLCipher"]}`.
            private struct Condition: Decodable {
                let platformNames: [String]?
                let config: String?
                let traits: [String]?
            }

            /// A kind's `_0`: `{"_0": "6"}` or `{"_0": ["-warnings-as-errors"]}`, or `{}`.
            struct Payload: Decodable {
                let string: String?
                let strings: [String]?

                enum CodingKeys: String, CodingKey { case value = "_0" }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    string  = try? container.decode(String.self, forKey: .value)
                    strings = try? container.decode([String].self, forKey: .value)
                }
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                kind          = try? container.decode([String: Payload].self, forKey: .kind)
                tool          = try? container.decode(String.self, forKey: .tool)
                isConditional = container.contains(.condition) && !((try? container.decodeNil(forKey: .condition)) ?? false)
                let condition = try? container.decode(Condition.self, forKey: .condition)
                platformNames = condition?.platformNames ?? []
                configuration = condition?.config
                traits        = condition?.traits
            }

            /// A `.linkedFramework` or `.linkedLibrary`, with the platforms it holds for.
            ///
            /// One conditional on a configuration is not carried: nothing here builds a
            /// package in one configuration or the other, so there is no answer to whether
            /// it holds. A linker's `unsafeFlags` is not carried either.
            var linkerSetting: SPMLinkerSetting? {
                guard tool == "linker", configuration == nil else {
                    return nil
                }
                if let framework = kind?["linkedFramework"]?.string {
                    return .init(item: .framework(framework), platforms: platforms, traits: traits)
                }
                if let library = kind?["linkedLibrary"]?.string {
                    return .init(item: .library(library), platforms: platforms, traits: traits)
                }
                return nil
            }

            /// A Swift setting a compile carries, with the platforms it holds for (B-77).
            /// One conditional on a configuration is not carried, for the reason a linker
            /// setting is not; nor is a kind with no compiler setting here yet
            /// (`interoperabilityMode`, `strictMemorySafety`, `treatAllWarnings`,
            /// `treatWarning`).
            var swiftSetting: SPMSwiftSetting? {
                guard tool == "swift", configuration == nil, let kind else {
                    return nil
                }
                if let feature = kind["enableUpcomingFeature"]?.string {
                    return .init(item: .upcomingFeature(feature), platforms: platforms, traits: traits)
                }
                if let feature = kind["enableExperimentalFeature"]?.string {
                    return .init(item: .experimentalFeature(feature), platforms: platforms, traits: traits)
                }
                if let name = kind["define"]?.string {
                    return .init(item: .define(name), platforms: platforms, traits: traits)
                }
                if let flags = kind["unsafeFlags"]?.strings {
                    return .init(item: .unsafeFlags(flags), platforms: platforms, traits: traits)
                }
                if let mode = kind["swiftLanguageMode"]?.string {
                    return .init(item: .languageMode(mode), platforms: platforms, traits: traits)
                }
                if let isolation = kind["defaultIsolation"]?.string {
                    return .init(item: .defaultIsolation(isolation), platforms: platforms, traits: traits)
                }
                return nil
            }

            /// The platforms the setting holds for; nil for every one.
            private var platforms: [String]? {
                platformNames.isEmpty ? nil : platformNames
            }

            /// The value of an unconditional `.define` for C or C++, as written.
            var unconditionalDefine: String? {
                unconditionalClangSetting("define")
            }

            /// The folder of an unconditional `.headerSearchPath` for C or C++, relative to
            /// the target's folder.
            var unconditionalHeaderSearchPath: String? {
                unconditionalClangSetting("headerSearchPath")
            }

            private func unconditionalClangSetting(_ name: String) -> String? {
                guard !isConditional, ["c", "cxx"].contains(tool ?? "") else {
                    return nil
                }
                return kind?[name]?.string
            }
        }

        init(from decoder: Decoder) throws {
            let c        = try decoder.container(keyedBy: CodingKeys.self)
            name         = try c.decode(String.self, forKey: .name)
            type         = try? c.decode(String.self, forKey: .type)
            path         = try? c.decode(String.self, forKey: .path)
            dependencies = (try? c.decode([SPMTargetDependency].self, forKey: .dependencies)) ?? []
            sources      = (try? c.decode([String].self, forKey: .sources)) ?? []
            exclude      = (try? c.decode([String].self, forKey: .exclude)) ?? []
            declaredResources = (try? c.decode([SPMResource].self, forKey: .resources)) ?? []
            let settings = (try? c.decode([SPMSetting].self, forKey: .settings)) ?? []
            swiftSettings = settings.compactMap(\.swiftSetting)
            cDefines     = settings.compactMap(\.unconditionalDefine)
            cHeaderSearchPaths = settings.compactMap(\.unconditionalHeaderSearchPath)
            linkerSettings = settings.compactMap(\.linkerSetting)
            publicHeadersPath = try? c.decode(String.self, forKey: .publicHeadersPath)
            url          = try? c.decode(String.self, forKey: .url)
            checksum     = try? c.decode(String.self, forKey: .checksum)
            pluginUsages = (try? c.decode([SPMPluginUsage].self, forKey: .pluginUsages)) ?? []
            overridePackageFolder = nil
        }

        // SPM default: Sources/<TargetName> relative to the package root — Tests/<TargetName>
        // for a test target — where the converter has not found the target under another of
        // SwiftPM's folders (`DefaultTargetFolders`).
        var sourcesRelativePath: String { path ?? (isTest ? "Tests/\(name)" : "Sources/\(name)") }

        /// A target with sources in the package that names no folder for them: the ones
        /// `DefaultTargetFolders` finds a folder for.
        var needsDefaultFolder: Bool {
            path == nil && (isCompilable || isSystemLibrary)
        }

        /// The target's folder under `packageFolder`, spelled as the walk spells a folder.
        /// A manifest may put a target at the package root — `path: ""` or `"."`
        /// (PLCrashReporter) — or end its path with a `/`, and each is the plain folder: a
        /// demand spelled `…/pkg/` is a second node for the package folder's own name.
        func folder(in packageFolder: String) -> String {
            PackageClangTarget.joined(packageFolder, PackageClangTarget.normalized(sourcesRelativePath))
        }

        /// The module the target compiles to. A target's name is free text — `semel-clang`,
        /// `swift-markdown` — and a Swift module name is an identifier, so SwiftPM mangles
        /// one into the other (`c99name`) and every `import` and `.swiftmodule` file uses
        /// the mangled form. The same rule here: any character that is not a letter, a
        /// digit or an underscore becomes an underscore, and a leading digit gets one in
        /// front. Wire names and formula funcs keep the target's own name.
        var moduleName: String { SwiftFormulaConverter.c99Identifier(name) }

        // systemLibrary targets (type == "system-target") wrap C system libraries
        // via a module.modulemap.  They have no Swift sources and cannot be compiled
        // with SwiftCompiler.
        var isSystemLibrary: Bool { type == "system-target" || type == "system" }
    }

    /// One entry of a target's `plugins:`, as `dump-package` emits it:
    /// `{"plugin": ["SwiftLint", "SwiftLintPlugin"]}`, the package absent for a plugin of
    /// the target's own package.
    struct SPMPluginUsage: Decodable, Equatable {
        let name: String
        let package: String?

        init(name: String, package: String?) {
            self.name    = name
            self.package = package
        }

        enum CodingKeys: String, CodingKey { case plugin }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let fields = try container.decode([String?].self, forKey: .plugin)
            guard let name = fields.first ?? nil else {
                throw DecodingError.dataCorruptedError(forKey: .plugin, in: container,
                                                       debugDescription: "a plugin usage names no plugin")
            }
            self.name    = name
            self.package = fields.dropFirst().first ?? nil
        }

        /// `SwiftLint (SwiftLintPlugin)`, or the name alone for the package's own plugin.
        var description: String {
            package.map { "\(name) (\($0))" } ?? name
        }
    }

    /// One `linkerSettings` entry the link carries (B-55).
    private struct SPMLinkerSetting: Equatable {
        enum Item: Equatable {
            /// `.linkedFramework("Foundation")`: `-framework Foundation`.
            case framework(String)
            /// `.linkedLibrary("z")`: `-lz`.
            case library(String)
        }

        let item: Item
        /// `.when(platforms:)` as SwiftPM names them (`macos`, `ios`); nil for every one.
        let platforms: [String]?
        /// `.when(traits:)`; nil when it names none.
        let traits: [String]?

        var frameworkName: String? {
            guard case .framework(let name) = item else { return nil }
            return name
        }

        var libraryName: String? {
            guard case .library(let name) = item else { return nil }
            return name
        }
    }

    /// One `swiftSettings` entry a compile carries (B-77).
    private struct SPMSwiftSetting: Equatable {
        enum Item: Equatable {
            /// `.enableUpcomingFeature("NonisolatedNonsendingByDefault")`.
            case upcomingFeature(String)
            /// `.enableExperimentalFeature("StrictConcurrency")`.
            case experimentalFeature(String)
            /// `.define("DEBUG")`: a compilation condition.
            case define(String)
            /// `.unsafeFlags(["-warnings-as-errors"])`, as they stand.
            case unsafeFlags([String])
            /// `.swiftLanguageMode(.v6)`, as the version string `6`.
            case languageMode(String)
            /// `.defaultIsolation(MainActor.self)` as `MainActor`, `.defaultIsolation(nil)`
            /// as `nonisolated`: what `-default-isolation` takes.
            case defaultIsolation(String)
        }

        let item: Item
        /// `.when(platforms:)` as SwiftPM names them (`macos`, `ios`); nil for every one.
        let platforms: [String]?
        /// `.when(traits:)`; nil when it names none.
        let traits: [String]?
    }

    /// What one target's compile takes from its `swiftSettings` on the platform being
    /// built, each kind a literal of its own on the compiler's configuration, so the
    /// compiler writes the flags and a diagnostic can name the setting.
    struct SwiftCompilerSettings: Equatable {
        var upcomingFeatures:     [String] = []
        var experimentalFeatures: [String] = []
        var defines:              [String] = []
        var unsafeFlags:          [String] = []
        var languageMode:         String?
        var defaultIsolation:     String?
    }

    /// The language modes swiftc takes, in order, as `-swift-version` spells them.
    static let knownLanguageModes = ["4", "4.2", "5", "6"]

    /// SwiftPM's language mode for a package's targets that declare none (B-77): of the
    /// manifest's `swiftLanguageModes`, the highest this compiler has; with none declared,
    /// the tools version's — 4.2 from 4.2, 5 from 5.x, 6 from 6.0 on. A package whose
    /// tools version is 6.2 compiles in Swift 6 mode though no target says so, and
    /// dropping that compiles it in swiftc's default, Swift 5, with other diagnostics and
    /// other meanings.
    static func packageLanguageMode(toolsVersion: String?, declaredModes: [String]?) -> String? {
        if let declaredModes, !declaredModes.isEmpty {
            return declaredModes.compactMap { knownLanguageModes.firstIndex(of: $0) }.max().map { knownLanguageModes[$0] }
        }
        guard let toolsVersion else {
            return nil
        }
        let components = toolsVersion.split(separator: ".").compactMap { Int($0) }
        guard let major = components.first else {
            return nil
        }
        let minor = components.dropFirst().first ?? 0
        switch major {
        case 6...:               return "6"
        case 5:                  return "5"
        case 4 where minor >= 2: return "4.2"
        case 4:                  return "4"
        default:                 return nil
        }
    }

    /// Whether a setting conditional on `platforms` — nil for every one — holds on
    /// `platform`, SwiftPM's name for the platform being built; with no platform known, only
    /// an unconditional one does.
    static func holds(platforms: [String]?, on platform: String?) -> Bool {
        guard let platforms else {
            return true
        }
        guard let platform else {
            return false
        }
        return platforms.contains(platform)
    }

    /// Whether a dependency or a setting conditional on `traits` — nil or empty for none —
    /// holds with `enabled`: when any trait it names is, as SwiftPM's trait condition reads.
    static func holds(traits: [String]?, enabled: Set<String>) -> Bool {
        guard let traits, !traits.isEmpty else {
            return true
        }
        return traits.contains(where: enabled.contains)
    }

    /// SwiftPM's name for the platform an SDK builds for, the name a `.when(platforms:)`
    /// uses: `iphonesimulator` builds for `ios`. nil for an SDK it has no name for, on
    /// which no platform-conditional setting holds.
    ///
    /// ISSUE: Mac Catalyst builds against `macosx` with a `-macabi` triple, and is read
    /// here as `macos`.
    static func swiftPMPlatformName(forSDK sdk: String) -> String? {
        switch sdk {
        case "macosx":                        return "macos"
        case "iphoneos", "iphonesimulator":   return "ios"
        case "appletvos", "appletvsimulator": return "tvos"
        case "watchos", "watchsimulator":     return "watchos"
        case "xros", "xrsimulator":           return "visionos"
        case "driverkit":                     return "driverkit"
        default:                              return nil
        }
    }

    // Handles the two dependency shapes emitted by different Swift versions:
    //   array form  – {"byName": ["Name", null]}
    //   object form – {"byName": {"name": "Name", "condition": null}}
    // Both local target names and external product names are extracted; the
    // distinction is resolved at formula-generation time via allTargetsByName.
    private struct SPMTargetDependency: Decodable {
        let targetName: String?
        /// For a `product` dependency, the package it names — `["Markdown", "swift-markdown",
        /// null, null]` — which is what decides whether that package is needed at all.
        let packageName: String?
        /// A `byName` dependency, which may be a local target or a product of any dependency.
        let isByName: Bool
        /// `.when(platforms:)` as SwiftPM names them (`macos`, `ios`); nil for every one.
        /// LanguageClient depends on ProcessEnv on macOS alone, and its
        /// `#if canImport(ProcessEnv)` hides `localProcessChannel` from a build without it.
        let platforms: [String]?
        /// `.when(traits:)`; nil when it names none. SQLite.swift's SQLCipher product is
        /// `.when(platforms: applePlatforms, traits: ["SQLCipher"])`.
        let traits: [String]?

        private struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(_ string: String)     { stringValue = string }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int)       { nil }
        }

        /// One element of the array form: a name, nothing, or an object — a product's
        /// module aliases, or the condition, `{"platformNames": ["macos"], "traits": […]}`,
        /// which is last.
        private enum Field: Decodable {
            case text(String)
            case object(platformNames: [String]?, traits: [String]?)
            case absent

            private enum ConditionKeys: String, CodingKey { case platformNames, traits }

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if container.decodeNil() {
                    self = .absent
                } else if let text = try? container.decode(String.self) {
                    self = .text(text)
                } else {
                    let object = try decoder.container(keyedBy: ConditionKeys.self)
                    self = .object(platformNames: try object.decodeIfPresent([String].self, forKey: .platformNames),
                                   traits:        try object.decodeIfPresent([String].self, forKey: .traits))
                }
            }

            var text: String? {
                guard case .text(let text) = self else { return nil }
                return text
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: AnyKey.self)
            var found: String?
            var package: String?
            var conditionPlatforms: [String]?
            var conditionTraits: [String]?
            var byName = false

            for key in ["byName", "target", "product"] {
                guard found == nil, container.contains(AnyKey(key)) else { continue }
                if let fields = try? container.decode([Field].self, forKey: AnyKey(key)) {
                    let texts = fields.compactMap(\.text)
                    found = texts.first
                    if key == "product", texts.count >= 2 { package = texts[1] }
                    // A condition on a configuration alone names no platform (`[]`): the
                    // dependency is kept, a package being built in no configuration here.
                    if let last = fields.last, case .object(let platformNames, let traits) = last {
                        if platformNames?.isEmpty == false {
                            conditionPlatforms = platformNames
                        }
                        conditionTraits = traits
                    }
                } else if let object = try? container.nestedContainer(keyedBy: AnyKey.self, forKey: AnyKey(key)),
                          let name   = try? object.decode(String.self, forKey: AnyKey("name")) {
                    found = name
                    if key == "product" { package = try? object.decode(String.self, forKey: AnyKey("package")) }
                }
                byName = (key == "byName")
            }
            targetName  = found
            packageName = package
            isByName    = byName
            platforms   = conditionPlatforms
            traits      = conditionTraits
        }
    }

    private struct SPMProduct: Decodable {
        let name: String
        let targets: [String]
        let productType: ProductType

        enum ProductType: Equatable { case executable, library(LibraryType), other }

        /// `.library(type:)` as the manifest declares it: `{"library": ["static"]}`.
        enum LibraryType: String { case `static`, dynamic, automatic }

        private struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(_ s: String)          { stringValue = s }
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int)       { nil }
        }

        enum CodingKeys: String, CodingKey { case name, targets, type }

        init(name: String, targets: [String], productType: ProductType) {
            self.name        = name
            self.targets     = targets
            self.productType = productType
        }

        init(from decoder: Decoder) throws {
            let c   = try decoder.container(keyedBy: CodingKeys.self)
            name    = try c.decode(String.self,   forKey: .name)
            targets = try c.decode([String].self, forKey: .targets)
            let tc  = try c.nestedContainer(keyedBy: AnyKey.self, forKey: .type)
            if tc.contains(AnyKey("executable")) {
                productType = .executable
            } else if tc.contains(AnyKey("library")) {
                // One-element array: `{"library": ["automatic"]}`. Strict on purpose — a
                // type this converter has never seen must not silently become one it has.
                let names = try tc.decode([String].self, forKey: AnyKey("library"))
                guard let name = names.first, let libraryType = LibraryType(rawValue: name) else {
                    throw DecodingError.dataCorruptedError(forKey: AnyKey("library"), in: tc,
                        debugDescription: "unknown library type \(names) for product '\(name)'")
                }
                productType = .library(libraryType)
            } else {
                productType = .other
            }
        }
    }

    // MARK: - Formula generation

    private func generateFormula(rootManifest: SPMManifest,
                                 externalManifests: [String: SPMManifest],
                                 rootPackageFolder: String,
                                 platform: String?,
                                 binaryArtifacts: [String: BinaryArtifactLocation] = [:],
                                 tests: TestBuild = TestBuild(),
                                 explicitModules: Bool,
                                 clangInfo:(SPMTarget, String, String) -> PackageClangTarget?,
                                 hasSwiftSource: (SPMTarget, String) -> Bool,
                                 resources: (SPMTarget, String) -> [PackageResource] = { _, _ in [] }) throws -> String {
        // Every lookup below walks the external packages in one fixed order. Dictionary
        // iteration order is seeded per process, so walking the dictionary itself let two
        // packages vending the same name resolve differently on every restart — and the
        // formula text is what every downstream graphSpec is derived from.
        let externalPackages = externalManifests.sorted { $0.key < $1.key }

        // A target with its package folder, what its own folder says about its language,
        // and the resources its folder holds (B-77), which is what every walk below asks.
        func placed(_ target: SPMTarget, in packageFolder: String?) -> SPMTarget {
            var placed = target
            let folder = target.folder(in: packageFolder ?? rootPackageFolder)
            placed.overridePackageFolder = packageFolder
            let manifest = packageFolder.flatMap { externalManifests[$0] } ?? rootManifest
            placed.packageName = manifest.name
            placed.packageLanguageMode = manifest.languageMode
            placed.packageDefaultLocalization = manifest.defaultLocalization
            // A dependency conditional on platforms is one only where it holds, as SwiftPM
            // builds it; the package is vendored whatever the platform, as SwiftPM
            // resolves it (`referencedDependencies`).
            placed.dependencies = target.dependencies.filter { Self.holds(platforms: $0.platforms, on: platform) }
            placed.clangInfo = clangInfo(target, folder, packageFolder ?? rootPackageFolder)
            placed.hasSwiftSource = hasSwiftSource(target, folder)
            placed.resources = resources(placed, folder)
            return placed
        }

        // Build combined target name → SPMTarget map.
        // External targets carry overridePackageFolder so buildFuncDef uses the
        // correct source root.  Root targets take precedence on any name conflict;
        // between external packages, the lexically first folder does.
        var allTargetsByName: [String: SPMTarget] = [:]
        for (extFolder, extManifest) in externalPackages {
            for target in extManifest.targets where allTargetsByName[target.name] == nil {
                allTargetsByName[target.name] = placed(target, in: extFolder)
            }
        }
        for target in rootManifest.targets {
            allTargetsByName[target.name] = placed(target, in: nil)  // root wins
        }

        // Resolves a dependency name to all SPMTargets it represents.
        // A direct target name returns one element; a product name returns every
        // target listed in that product so multi-target products are fully covered.
        func allTargetsNamed(_ name: String) -> [SPMTarget] {
            if let t = allTargetsByName[name] { return [t] }
            for (extFolder, extManifest) in externalPackages {
                guard let product = extManifest.products.first(where: { $0.name == name }) else { continue }
                return product.targets.compactMap { targetName in
                    extManifest.targets.first(where: { $0.name == targetName }).map { placed($0, in: extFolder) }
                }
            }
            return []
        }

        var blocks: [String] = []
        var emittedFuncs = Set<String>()
        // Every Swift target an Objective-C target reaches, which writes its Objective-C
        // interface for it to import (B-77 item 4). Sorted walks, so the set is the same
        // on every run.
        var importedByObjectiveC = Set<String>()
        for target in allTargetsByName.values.sorted(by: { $0.name < $1.name }) where target.clangInfo?.hasObjectiveC == true {
            for swiftTarget in collectSwiftTargetsReachedThroughClang(root: target, lookupAll: allTargetsNamed) {
                importedByObjectiveC.formUnion(collectTransitiveTargets(root: swiftTarget, lookupAll: allTargetsNamed).map(\.name))
            }
        }
        // Every binary target a product reaches whose artifact cannot be used, by its key,
        // with the products reaching it.
        var unbuiltBinaryTargets: [String: (target: SPMTarget, location: BinaryArtifactLocation, reachingProducts: Set<String>)] = [:]
        // Every Swift target a product reaches whose sources only its plugins would make, by
        // `<package folder>/<target>`.
        var pluginOnlyTargets: [String: PluginOnlyTarget] = [:]
        // Every package macro a product reaches that this build's platform cannot run, by
        // `<package folder>/<target>` (B-80).
        var macrosForAnotherPlatform: [String: MacroForAnotherPlatform] = [:]

        // A binary target's `.xcframework`, when it is one that is there (B-77).
        func binaryKey(_ target: SPMTarget) -> String {
            "\(target.overridePackageFolder ?? rootPackageFolder)/\(target.name)"
        }
        func binaryLocation(_ target: SPMTarget) -> BinaryArtifactLocation {
            binaryArtifacts[binaryKey(target)] ?? .missing(target.folder(in: target.overridePackageFolder ?? rootPackageFolder))
        }
        func xcframework(of target: SPMTarget) -> String? {
            guard case .xcframework(let folder) = binaryLocation(target) else {
                return nil
            }
            return folder
        }
        // The binary targets reachable from `root` whose `.xcframework` is there, which is
        // what a compile or a link of what reaches them is given.
        func usableBinaryTargets(from root: SPMTarget) -> [SPMTarget] {
            collectReachableBinaryTargets(root: root, lookupAll: allTargetsNamed).filter(isUsable)
        }
        // A binary target whose `.xcframework` is there, or whose crate cargo builds.
        func isUsable(_ target: SPMTarget) -> Bool {
            switch binaryLocation(target) {
            case .xcframework, .crate:      return true
            case .missing, .notAnXCFramework: return false
            }
        }

        // Every binary target `roots` reach, once, in the order met: each has its slice
        // chosen by a node of its own, named before anything that uses it. One whose
        // artifact cannot be used is recorded against `reachingProduct` instead.
        func sliceSelectedBinaryTargets(reachedFrom roots: [SPMTarget], reachingProduct: String) -> [SPMTarget] {
            var binaryTargets: [SPMTarget] = []
            var collectedBinary = Set<String>()
            for rootTarget in roots {
                for target in collectReachableBinaryTargets(root: rootTarget, lookupAll: allTargetsNamed) {
                    let key = binaryKey(target)
                    guard isUsable(target) else {
                        unbuiltBinaryTargets[key, default: (target, binaryLocation(target), [])].reachingProducts.insert(reachingProduct)
                        continue
                    }
                    guard collectedBinary.insert(key).inserted else { continue }
                    binaryTargets.append(target)
                    let fn = sliceFuncName(for: target.name)
                    guard emittedFuncs.insert(fn).inserted else { continue }
                    switch binaryLocation(target) {
                    case .xcframework(let xcframework):
                        blocks.append(sliceFuncDef(target: target, xcframework: xcframework, rootPackageFolder: rootPackageFolder))
                    case .crate(let packageFolder, let crate):
                        blocks += crateFuncDefs(target: target, crate: crate, packageFolder: packageFolder,
                                                rootPackageFolder: rootPackageFolder)
                    case .missing, .notAnXCFramework:
                        continue
                    }
                }
            }
            return binaryTargets
        }

        // All transitively reachable targets in dependency-first order so each func
        // is defined before any func that references it.  Seeded from *every* root —
        // every target a product vends, not just the first: a multi-target product would
        // otherwise link only one of them, and a product whose first target is a
        // system library would collapse to nothing at all.
        func reachedTargets(from roots: [SPMTarget]) -> (swift: [SPMTarget], clang: [SPMTarget]) {
            var allTargets: [SPMTarget] = []
            var collected = Set<String>()
            // And every C target reached, whose objects the product links too (B-54).
            var clangTargets: [SPMTarget] = []
            var collectedClang = Set<String>()
            for rootTarget in roots {
                for target in collectTransitiveTargets(root: rootTarget, lookupAll: allTargetsNamed) {
                    guard collected.insert(target.name).inserted else { continue }
                    allTargets.append(target)
                }
                // The product's own target first when it is a C one — a C executable's
                // `main.c`, a library vending a C target — since the walk below starts
                // from a target's dependencies and never counts the target itself.
                let ownClangTarget = rootTarget.isClangTarget ? [rootTarget] : []
                for target in ownClangTarget + collectTransitiveClangTargets(root: rootTarget, lookupAll: allTargetsNamed) {
                    guard collectedClang.insert(target.name).inserted else { continue }
                    clangTargets.append(target)
                }
            }
            // A Swift target reached only through a C target is the product's too, compiled
            // and linked: Firebase's Objective-C `FirebaseCore` depends on the Swift
            // `FirebaseCoreInternal`, and imports it (B-77 item 4). The walk above stops at a
            // C target, so the C targets are walked again for what they reach, until nothing
            // new is found.
            var unwalked = clangTargets
            while let clangTarget = unwalked.popLast() {
                for swiftTarget in collectSwiftTargetsReachedThroughClang(root: clangTarget, lookupAll: allTargetsNamed) {
                    for target in collectTransitiveTargets(root: swiftTarget, lookupAll: allTargetsNamed)
                    where collected.insert(target.name).inserted {
                        allTargets.append(target)
                        for reached in collectTransitiveClangTargets(root: target, lookupAll: allTargetsNamed)
                        where collectedClang.insert(reached.name).inserted {
                            clangTargets.append(reached)
                            unwalked.append(reached)
                        }
                    }
                }
            }
            return (allTargets, clangTargets)
        }

        // The package's own targets a test target reaches, itself aside: SwiftPM compiles
        // every target of a package whose tests it builds with testing enabled, and one
        // compiled both ways would be linked twice. A dependency's are compiled once.
        func testableTargets(reachedFrom testTarget: SPMTarget) -> Set<String> {
            Set(reachedTargets(from: [testTarget]).swift.filter { $0.overridePackageFolder == nil && $0.name != testTarget.name }.map(\.name))
        }
        // In a debug build, the targets the tests reach are compiled once, with testing
        // enabled and their call graphs asked for, and that compile is the products' as well
        // as the tests': `swift build` enables testing in debug too, and a second compile
        // differing only in `-enable-testing` doubled the work of every edit to a library
        // the tests reach. A release build keeps its products' compiles as `swift build -c
        // release` has them, and compiles these again for the tests (`testableCompiler…`).
        let testedTargets = tests.targets.compactMap { allTargetsByName[$0] }
        let compiledForTesting: Set<String> = try isReleaseBuild
            ? []
            : testedTargets.reduce(into: Set<String>()) { union, testTarget in
                union.formUnion(testableTargets(reachedFrom: testTarget))
            }.subtracting(testedTargets.map(\.name))

        for product in productsToBuild(in: rootManifest) {
            let productRoots = product.targets.flatMap(allTargetsNamed)
            let binaryTargets = sliceSelectedBinaryTargets(reachedFrom: productRoots, reachingProduct: product.name)
            let (allTargets, clangTargets) = reachedTargets(from: productRoots)

            // A product that reduces to no compilable targets — GRDB's `GRDBSQLite`
            // library vends nothing but a .systemLibrary — has no object files to link.
            // Emitting a SwiftLinker for it anyway leaves its required `input` port
            // unwired, which fails the entire ProjectBuilder rather than just that product.
            // One vending only binary targets — Sparkle's — has no linker either, but its
            // funcs are what an app links it by, so they are written (B-77).
            let compiles = !allTargets.isEmpty || !clangTargets.isEmpty
            guard compiles || !binaryTargets.isEmpty else { continue }

            // Each C target's headers as the tree a Swift importer takes, before the compilers
            // that name it (B-55).
            for target in clangTargets {
                let fn = headerTreeFuncName(for: target.name)
                guard emittedFuncs.insert(fn).inserted else { continue }
                blocks.append(headerTreeFuncDef(target: target, packageFolder: rootPackageFolder))
            }

            // A Swift target with plugins and no source of its own would reach `swiftc` with
            // nothing to compile: what it compiles is what its plugins would generate, and
            // none is run (B-77).
            for target in allTargets where !target.pluginUsages.isEmpty && !target.hasSwiftSource {
                pluginOnlyTargets["\(target.overridePackageFolder ?? rootPackageFolder)/\(target.name)"] =
                    PluginOnlyTarget(package: target.packageName ?? rootManifest.name, target: target.name,
                                     plugins: target.pluginUsages.map(\.description))
            }

            // Every package macro the product's targets use, built before the compiles that
            // load it (B-80).
            blocks += try macroExecutableFuncDefs(reachedFrom: allTargets, packageFolder: rootPackageFolder, platform: platform,
                                                  lookupAll: allTargetsNamed, compiledForTesting: compiledForTesting,
                                                  emittedFuncs: &emittedFuncs, unbuilt: &macrosForAnotherPlatform,
                                                  explicitModules: explicitModules)

            // Emit one func definition per unique target (shared across products).
            for target in allTargets {
                let fn = compilerFuncName(for: target.name)
                guard !emittedFuncs.contains(fn) else { continue }
                blocks.append(try buildFuncDef(target: target,
                                               packageFolder: rootPackageFolder,
                                               platform: platform,
                                               lookupAll: allTargetsNamed,
                                               binaryTargets: usableBinaryTargets(from: target),
                                               generatedSwift: generatedSwift(for: target, packageFolder: rootPackageFolder,
                                                                              binaryArtifacts: binaryArtifacts),
                                               writesObjectiveCInterface: importedByObjectiveC.contains(target.name),
                                               literals: Self.testingLiterals(for: target, compiledForTesting: compiledForTesting)))
                emittedFuncs.insert(fn)
            }

            // Each target's resource bundle, once, and the product's tree of them (B-77):
            // emitted for every product, empty or not, so an app can name it without
            // knowing which targets carry resources. A C target's bundle is built as a Swift
            // one's is, as SwiftPM builds it (PLCrashReporter's privacy manifest).
            var bundleWires: [String] = []
            var macBundleWires: [String] = []
            for target in allTargets + clangTargets where !target.resources.isEmpty {
                let fn = FormulaIdentifier.bundleFunc(forTarget: target.name)
                if emittedFuncs.insert(fn).inserted {
                    blocks += resourceBundleFuncDefs(target: target, rootPackageFolder: rootPackageFolder)
                }
                if emittedFuncs.insert(assetCatalogFuncName(for: target.name)).inserted,
                   let assets = assetCatalogFuncDef(target: target, rootPackageFolder: rootPackageFolder) {
                    blocks.append(assets)
                }
                bundleWires.append("        '\(target.name)': \(fn)().files")
                macBundleWires.append("        '\(target.name)': \(FormulaIdentifier.macBundleFunc(forTarget: target.name))().files")
            }
            blocks.append(
                "func \(FormulaIdentifier.bundlesFunc(forProduct: product.name))() =\n" +
                "    TreeMerger(input: [" + (bundleWires.isEmpty ? "" : "\n" + bundleWires.joined(separator: ",\n") + "\n    ") + "]).files")
            blocks.append(
                "func \(FormulaIdentifier.macBundlesFunc(forProduct: product.name))() =\n" +
                "    TreeMerger(input: [" + (macBundleWires.isEmpty ? "" : "\n" + macBundleWires.joined(separator: ",\n") + "\n    ") + "]).files")
            for target in clangTargets {
                let fn = preprocessorFuncName(for: target.name)
                guard !emittedFuncs.contains(fn) else { continue }
                blocks += buildPreprocessorFuncDef(target: target,
                                                   packageFolder: rootPackageFolder,
                                                   lookupAll: allTargetsNamed)
                emittedFuncs.insert(fn)
            }

            // Linker configuration.
            //
            // `outputName` is both the file the linker writes and the name the product is
            // published under: ProjectBuilder turns a formula product's label into its
            // path in the output file system.  Labelling the block with the bare product
            // name instead published a linked lib<name>.dylib as plain "<name>", so the
            // file's content and its name disagreed.
            //
            // Which artifact a library becomes follows its declared type. `.dynamic` is
            // the one case SPM links as a dylib. `.automatic` is not "SPM picks dynamic":
            // SPM never links an automatic library on its own (`swift build --product L`
            // leaves only object files) and links it statically into whatever executable
            // depends on it — so an archive is the artifact closest to what SPM would do,
            // and the old "always a dylib" was an assumption, not a choice (B-09).
            let (linkage, outputName): (SwiftLinkage, String) = switch product.productType {
                case .library(.dynamic):                     (.dynamicLibrary, "lib\(product.name).dylib")
                case .library(.static), .library(.automatic): (.staticArchive,  "lib\(product.name).a")
                case .executable, .other:                    (.executable,     product.name)
            }
            // A linked product finds a binary target's framework beside itself, where
            // SwiftPM puts one for a product it builds (B-77). An archive is not linked.
            let linksBinaryTargets = !binaryTargets.isEmpty && linkage != .staticArchive
            var linkerLiterals = ["linkage":    linkage.rawValue,
                                  "outputName": outputName]
            if linksBinaryTargets {
                linkerLiterals[SwiftLinkerConfiguration.frameworksRunpathKey] = "@loader_path"
            }
            let linkerConfig = Self.configurationExpression(
                namespace: SwiftLinkerConfiguration.settingNamespace,
                packageFolder: buildRoot(defaultingTo: rootPackageFolder),
                literals: linkerLiterals)

            // One object per source file of every C target reached: the for-each expands
            // over the target folder's manifest, which ProjectBuilder wires for exactly
            // that. And the tree of objects of every compiled Swift target, all transitive
            // deps included: one object from a whole-module compile, one per file from a
            // batch one (B-172).
            let swiftObjectTrees = allTargets.map { t in
                "'\(t.name)': \(compilerFuncName(for: t.name))().objects"
            }
            var objectWires: [String] = []
            for target in clangTargets {
                objectWires += clangObjectEntries(target: target, packageFolder: rootPackageFolder, lookupAll: allTargetsNamed,
                                                  explicitModules: explicitModules)
            }

            // Every system library the product reaches, so a vendored static archive
            // dropped in one of those folders is linked in.  The linker needs the same
            // folders the compiler already gets for their module maps — see
            // SwiftLinker.libraryFolders.
            var systemLibraryFolderWires: [String] = []
            var wiredSystemLibraries = Set<String>()
            for target in allTargets {
                for systemLibrary in collectTransitiveSystemLibraries(root: target, lookupAll: allTargetsNamed) {
                    guard wiredSystemLibraries.insert(systemLibrary.name).inserted else { continue }
                    let libraryPkgRoot = systemLibrary.overridePackageFolder ?? rootPackageFolder
                    let folderPath     = systemLibrary.folder(in: libraryPkgRoot)
                    systemLibraryFolderWires.append("            '\(systemLibrary.name)': Folder(path: '\(folderPath)').manifest")
                }
            }

            var linkerArgs = "        configuration: ['config': \(linkerConfig)]"
            if !objectWires.isEmpty {
                linkerArgs += ",\n        input: [\n" + objectWires.joined(separator: ",\n") + "\n        ]"
            }
            if !systemLibraryFolderWires.isEmpty {
                linkerArgs += ",\n        libraryFolders: [\n" + systemLibraryFolderWires.joined(separator: ",\n") + "\n        ]"
            }

            // What the product's objects need at link beyond themselves (B-55): every
            // framework and library a target it reaches names, and the C++ runtime when one
            // of its C targets has C++. Defined for every product, empty or not, so a
            // formula linking the product's objects — an app — names it without knowing;
            // wired to this product's own linker when it says anything.
            let requirements = (allTargets + clangTargets).reduce(LinkRequirements.none) { union, target in
                union.union(target.linkRequirements(platform: platform))
            }
            let requirementsFunc = FormulaIdentifier.linkRequirementsFunc(forProduct: product.name)
            let requirementsLiterals = requirements.properties.sorted { $0.key < $1.key }
                                                              .map { "\($0.key): '\($0.value)'" }
                                                              .joined(separator: ", ")
            blocks.append("func \(requirementsFunc)() =\n    SettingsLiteral(\(requirementsLiterals)).output")
            if !requirements.isEmpty {
                linkerArgs += ",\n        linkRequirements: ['\(product.name)': \(requirementsFunc)().output]"
            }

            // Every binary target's slice the product reaches, as a tree an app compiles and
            // links against (B-77), and the dynamic frameworks among them as the tree it
            // embeds: defined for every product, empty or not, as `bundles_P()` is, so an app
            // names them without knowing. A static library slice is in neither — its archive
            // goes with the product's objects — and a static framework only in the first, as
            // its archive is linked in and loaded from nowhere (B-77 item 3, 12).
            let frameworksFunc = FormulaIdentifier.frameworksFunc(forProduct: product.name)
            func sliceTreeFunc(named function: String, port: String) -> String {
                let wires = binaryTargets.map { "        '\($0.name)': \(sliceFuncName(for: $0.name))().\(port)" }
                return "func \(function)() =\n" +
                       "    TreeMerger(input: [" + (wires.isEmpty ? "" : "\n" + wires.joined(separator: ",\n") + "\n    ") + "]).files"
            }
            blocks.append(sliceTreeFunc(named: frameworksFunc, port: "frameworks"))
            blocks.append(sliceTreeFunc(named: FormulaIdentifier.embeddedFrameworksFunc(forProduct: product.name),
                                        port: "embeddedFrameworks"))
            let libraryWires = binaryTargets.map { "'\($0.name)': \(sliceFuncName(for: $0.name))().libraries" }
            let linkedTrees = swiftObjectTrees + (linksBinaryTargets ? libraryWires : [])
            if !linkedTrees.isEmpty {
                linkerArgs += ",\n        objectTrees: [\n" + linkedTrees.map { "            " + $0 }.joined(separator: ",\n") + "\n        ]"
            }
            if linksBinaryTargets {
                linkerArgs += ",\n        frameworkTrees: ['\(product.name)': \(frameworksFunc)().files]"
            }

            // What another formula needs to consume this product — an app that imports and
            // links it — as two trees it can name without knowing what is behind them:
            // every transitive target's module, and every object the product links. The
            // funcs are the product's public face; the product statement is for this
            // package's own output.
            let moduleWires = allTargets.map { t in
                "            '\(t.moduleName).swiftmodule': \(compilerFuncName(for: t.name))().swiftmodule"
            }
            // A .swiftmodule records the Clang modules it was built against, so a consumer
            // loading it needs their module maps on its import path too: every C target
            // and system library the product reaches travels in the same tree — a system
            // library's folder, and a C target's header tree — under the target's name.
            var moduleMapTrees: [String] = []
            var wiredModuleMaps = Set<String>()
            for target in allTargets {
                for systemLibrary in collectTransitiveSystemLibraries(root: target, lookupAll: allTargetsNamed)
                where wiredModuleMaps.insert(systemLibrary.name).inserted {
                    let folder = systemLibrary.folder(in: systemLibrary.overridePackageFolder ?? rootPackageFolder)
                    moduleMapTrees.append(Self.folderTreeWire(name: systemLibrary.name, folder: folder))
                }
                for clangTarget in collectTransitiveClangTargets(root: target, lookupAll: allTargetsNamed)
                where wiredModuleMaps.insert(clangTarget.name).inserted {
                    moduleMapTrees.append(headerTreeWire(for: clangTarget.name))
                }
            }
            // And a C target no Swift one reaches: the product's own, for whoever imports it.
            for clangTarget in clangTargets where wiredModuleMaps.insert(clangTarget.name).inserted {
                moduleMapTrees.append(headerTreeWire(for: clangTarget.name))
            }
            // A static library slice's headers, for whoever imports it; a framework carries
            // its own and its tree here is empty.
            for target in binaryTargets where wiredModuleMaps.insert(target.name).inserted {
                moduleMapTrees.append(binaryHeadersWire(for: target.name))
            }
            let swiftModulesTree = moduleWires.isEmpty
                ? "'swift': TreeBuilder(input: []).files"
                : "'swift': TreeBuilder(input: [\n" + moduleWires.joined(separator: ",\n") + "\n        ]).files"
            blocks.append(
                "func \(FormulaIdentifier.modulesFunc(forProduct: product.name))() =\n" +
                "    TreeMerger(input: [\n" +
                "        " + ([swiftModulesTree] + moduleMapTrees).joined(separator: ",\n        ") + "\n" +
                "    ]).files")
            // The C objects, each Swift target's tree of objects under the target's name — two
            // targets' batch compiles each write `resource_bundle_accessor.swift.o` — and every
            // static library slice's archive beside them, which an app links as it links them.
            let swiftObjectsUnderTargets = allTargets.map { t in
                "'\(t.name)': TreeMerger(under: '\(t.name)', input: ['objects': \(compilerFuncName(for: t.name))().objects]).files"
            }
            let objectsTree = objectWires.isEmpty
                ? "'objects': TreeBuilder(input: []).files"
                : "'objects': TreeBuilder(input: [\n" + objectWires.map { "    " + $0 }.joined(separator: ",\n") + "\n        ]).files"
            blocks.append(
                "func \(FormulaIdentifier.objectsFunc(forProduct: product.name))() =\n" +
                "    TreeMerger(input: [\n" +
                "        " + ([objectsTree] + swiftObjectsUnderTargets + libraryWires).joined(separator: ",\n        ") + "\n" +
                "    ]).files")

            guard compiles else { continue }
            let block =
                "product '\(outputName)' =\n" +
                "    SwiftLinker(\n" +
                linkerArgs + "\n" +
                "    ).output"
            blocks.append(block)
        }

        // ── each test target the formula asks for (B-172) ─────────────────────
        // Built as a product is, from the same funcs wherever they are the same nodes, with
        // two differences: every target of the package the tests reach is compiled with
        // testing enabled, which is what `@testable import` reads — in a release build a
        // second time, beside the product's; and the objects are linked into a loadable
        // bundle `xctest` runs, laid out as a Mac `.xctest`.
        for testTarget in testedTargets {
            let binaryTargets = sliceSelectedBinaryTargets(reachedFrom: [testTarget], reachingProduct: testTarget.name)
            let (swiftTargets, clangTargets) = reachedTargets(from: [testTarget])
            // Those compiled with testing enabled by a func of their own, beside the
            // product's: none in a debug build, whose products' compiles are those.
            let testable = testableTargets(reachedFrom: testTarget).subtracting(compiledForTesting)

            for target in clangTargets where emittedFuncs.insert(headerTreeFuncName(for: target.name)).inserted {
                blocks.append(headerTreeFuncDef(target: target, packageFolder: rootPackageFolder))
            }
            for target in swiftTargets where !target.pluginUsages.isEmpty && !target.hasSwiftSource {
                pluginOnlyTargets["\(target.overridePackageFolder ?? rootPackageFolder)/\(target.name)"] =
                    PluginOnlyTarget(package: target.packageName ?? rootManifest.name, target: target.name,
                                     plugins: target.pluginUsages.map(\.description))
            }
            blocks += try macroExecutableFuncDefs(reachedFrom: swiftTargets, packageFolder: rootPackageFolder, platform: platform,
                                                  lookupAll: allTargetsNamed, compiledForTesting: compiledForTesting,
                                                  emittedFuncs: &emittedFuncs, unbuilt: &macrosForAnotherPlatform,
                                                  explicitModules: explicitModules)
            // The modules whose code the walk follows: the test target's and the package's
            // own, compiled with testing enabled. A dependency's calls are outside calls,
            // which the list classifies.
            var callGraphWires: [String] = []
            for target in swiftTargets {
                let isTestTarget = target.name == testTarget.name
                let compiledWith = isTestTarget || testable.contains(target.name) ? testable : []
                let walked = isTestTarget || testable.contains(target.name) || compiledForTesting.contains(target.name)
                if walked {
                    callGraphWires.append("            '\(target.name)': \(compilerFuncName(for: target.name, testable: compiledWith))().callGraph")
                }
                guard emittedFuncs.insert(compilerFuncName(for: target.name, testable: compiledWith)).inserted else { continue }
                // The test target finds XCTest, and writes no module: nothing imports it.
                var literals = isTestTarget
                    ? ["findsTestingModules": "true", "emitsModule": "false"]
                    : Self.testingLiterals(for: target, compiledForTesting: compiledForTesting)
                if walked {
                    literals["callGraph"] = "true"
                }
                blocks.append(try buildFuncDef(target: target,
                                               packageFolder: rootPackageFolder,
                                               platform: platform,
                                               lookupAll: allTargetsNamed,
                                               binaryTargets: usableBinaryTargets(from: target),
                                               generatedSwift: generatedSwift(for: target, packageFolder: rootPackageFolder,
                                                                              binaryArtifacts: binaryArtifacts),
                                               writesObjectiveCInterface: importedByObjectiveC.contains(target.name),
                                               testable: compiledWith,
                                               literals: literals))
            }
            for target in clangTargets where emittedFuncs.insert(preprocessorFuncName(for: target.name)).inserted {
                blocks += buildPreprocessorFuncDef(target: target, packageFolder: rootPackageFolder, lookupAll: allTargetsNamed)
            }
            // Every resource bundle the bundle's code reads, the test target's own among them,
            // laid out for the Mac at the `.xctest`'s top, where the generated `Bundle.module`
            // looks for a bundle beside the code that asks.
            var bundleWires: [String] = []
            for target in swiftTargets + clangTargets where !target.resources.isEmpty {
                if emittedFuncs.insert(FormulaIdentifier.bundleFunc(forTarget: target.name)).inserted {
                    blocks += resourceBundleFuncDefs(target: target, rootPackageFolder: rootPackageFolder)
                }
                if emittedFuncs.insert(assetCatalogFuncName(for: target.name)).inserted,
                   let assets = assetCatalogFuncDef(target: target, rootPackageFolder: rootPackageFolder) {
                    blocks.append(assets)
                }
                bundleWires.append("        'bundle \(target.name)': \(FormulaIdentifier.macBundleFunc(forTarget: target.name))().files")
            }
            blocks += testBundleFuncDefs(testTarget: testTarget, swiftTargets: swiftTargets, clangTargets: clangTargets,
                                         binaryTargets: binaryTargets, testable: testable, bundleWires: bundleWires,
                                         rootPackageFolder: rootPackageFolder, platform: platform, lookupAll: allTargetsNamed,
                                         explicitModules: explicitModules)
            blocks += testProducts(testTarget: testTarget, data: tests.data, rootPackageFolder: rootPackageFolder,
                                   walk: (list: tests.callList, callGraphs: callGraphWires))
        }

        guard unbuiltBinaryTargets.isEmpty else {
            throw SwiftPackageConversionError.binaryTargetsNotBuilt(unbuiltBinaryTargets.sorted { $0.key < $1.key }.compactMap { _, reached in
                reached.target.binaryArtifact.map { artifact in
                    UnbuiltBinaryTarget(package:       reached.target.packageName ?? rootManifest.name,
                                        packageFolder: reached.target.overridePackageFolder ?? rootPackageFolder,
                                        target:        reached.target.name,
                                        artifact:      artifact,
                                        location:      reached.location,
                                        products:      reached.reachingProducts.sorted())
                }
            })
        }
        guard pluginOnlyTargets.isEmpty else {
            throw SwiftPackageConversionError.sourcesOnlyFromPlugins(pluginOnlyTargets.sorted { $0.key < $1.key }.map(\.value))
        }
        guard macrosForAnotherPlatform.isEmpty else {
            throw SwiftPackageConversionError.macrosForAnotherPlatform(macrosForAnotherPlatform.sorted { $0.key < $1.key }.map(\.value),
                                                                       platform: platform)
        }
        return blocks.joined(separator: "\n\n")
    }

    /// A system library's folder, its module map in it, as a tree under `name`, for a
    /// product's module tree: `'GRDBSQLite': FolderTreeBuilder(under: 'GRDBSQLite', folder: [...]).files`.
    private static func folderTreeWire(name: String, folder: String) -> String {
        "'\(name)': FolderTreeBuilder(under: '\(name)', folder: ['folder': Folder(path: '\(folder)').manifest]).files"
    }

    // Every product the package should actually produce.
    //
    // `swift build` builds an executable target whether or not a product lists it, and
    // manifests rely on that: this repository's own root manifest declares no products at
    // all and still yields the `semel` binary.  Emitting only declared products
    // produced an empty formula and, worse, no error explaining the silence.
    //
    // Only executables are synthesised.  A library target with no product is an internal
    // dependency of one that does have a product, and a test target is built apart from
    // the products, only when a formula asks (`includesTests`).
    private func productsToBuild(in manifest: SPMManifest) -> [SPMProduct] {
        var result = manifest.products.filter { $0.productType != .other }

        let alreadyCovered = Set(result.flatMap { $0.targets })
        for target in manifest.targets
        where target.type == "executable" && !alreadyCovered.contains(target.name) {
            result.append(SPMProduct(name: target.name, targets: [target.name], productType: .executable))
        }
        return result
    }

    /// The targets a dependency of a walk from `root` reaches, as every walk below follows
    /// them: what `lookupAll` resolves `name` to, less any executable target. A target
    /// names an executable product to have it built beside its own — `semelserv` names
    /// `semel-confine` — and SwiftPM links it into none: linked, its `main` would be the
    /// dependent's second. A test bundle has no `main` of its own, and SwiftPM links the
    /// executables its tests import into it, so a walk from a test target keeps them.
    ///
    /// TODO: an executable named this way is not built beside its dependent either; a
    /// build that needs it there, as `semelserv` does `semel-confine`, builds it as a
    /// product of its own.
    private func dependencyTargets(named name: String, from root: SPMTarget,
                                   lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        let targets = lookupAll(name)
        guard !root.isTest else {
            return targets
        }
        return targets.filter { !$0.isExecutable }
    }

    // Returns all targets reachable from `root` in dependency-first topological
    // order (leaves first, root last). `lookupAll` resolves a dependency name to
    // every target it covers (one for a named target, several for a product).
    private func collectTransitiveTargets(root: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        var ordered: [SPMTarget] = []
        var visited  = Set<String>()

        func visit(_ target: SPMTarget) {

            guard !visited.contains(target.name) else {
                return
            }

            // System-library targets (module.modulemap wrappers) have no Swift
            // sources.  Skip them here; buildFuncDef handles them separately via
            // inputModuleMapFolders when they appear as a dependency. A C target has
            // none either: its objects come through the clang nodes and its headers
            // reach Swift as a tree on moduleTrees. Nor has a binary target, whose slice
            // reaches the compile and the link as trees of its own (B-77). Nor is a macro
            // a dependency's: it is run by the compile, not imported or linked, so the walk
            // stops at one unless it starts there (B-80).
            guard !target.isSystemLibrary, !target.isClangTarget, !target.isBinary else {
                return
            }
            guard !target.isMacro || target.name == root.name else {
                return
            }

            visited.insert(target.name)

            for dep in target.dependencies {
                if let depName = dep.targetName {
                    for depTarget in dependencyTargets(named: depName, from: root, lookupAll: lookupAll) {
                        visit(depTarget)
                    }
                }
            }

            ordered.append(target)
        }

        visit(root)
        return ordered
    }

    // Every system-library target reachable from `root`, in encounter order — directly,
    // or through any chain of regular targets. `collectTransitiveTargets` deliberately
    // stops at system libraries because they have nothing to compile; this walks past
    // them to find the ones a target needs on its import path but never names.
    private func collectTransitiveSystemLibraries(root: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        var ordered: [SPMTarget] = []
        var visited = Set<String>()
        var collected = Set<String>()

        func visit(_ target: SPMTarget) {

            guard visited.insert(target.name).inserted else {
                return
            }

            for dep in target.dependencies {
                guard let depName = dep.targetName else {
                    continue
                }

                for depTarget in dependencyTargets(named: depName, from: root, lookupAll: lookupAll) where !depTarget.isMacro {
                    guard depTarget.isSystemLibrary else {
                        visit(depTarget)
                        continue
                    }
                    guard collected.insert(depTarget.name).inserted else { continue }
                    ordered.append(depTarget)
                }
            }
        }

        visit(root)
        return ordered
    }

    /// Every binary target reachable from `root`, `root` included: a product may vend one
    /// directly — Sparkle's only product is its binary target — or reach one through its
    /// targets' dependencies.
    private func collectReachableBinaryTargets(root: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        var ordered: [SPMTarget] = []
        var visited = Set<String>()

        func visit(_ target: SPMTarget) {
            guard visited.insert(target.name).inserted else {
                return
            }
            if target.isBinary {
                ordered.append(target)
            }
            for dependency in target.dependencies {
                for dependencyTarget in dependency.targetName.map({ dependencyTargets(named: $0, from: root, lookupAll: lookupAll) }) ?? [] where !dependencyTarget.isMacro {
                    visit(dependencyTarget)
                }
            }
        }

        visit(root)
        return ordered
    }

    // Every C target reachable from `root` — directly, or through any chain of Swift or C
    // targets, since a C target may depend on another (cmark-gfm-extensions on cmark-gfm).
    // Encounter order; system libraries are not C targets and are left to their own walk.
    private func collectTransitiveClangTargets(root: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        var ordered: [SPMTarget] = []
        var visited = Set<String>()

        func visit(_ target: SPMTarget) {
            guard visited.insert(target.name).inserted else {
                return
            }
            for dep in target.dependencies {
                guard let depName = dep.targetName else {
                    continue
                }
                for depTarget in dependencyTargets(named: depName, from: root, lookupAll: lookupAll) where !depTarget.isSystemLibrary && !depTarget.isMacro {
                    if depTarget.isClangTarget, !ordered.contains(where: { $0.name == depTarget.name }) {
                        ordered.append(depTarget)
                    }
                    visit(depTarget)
                }
            }
        }

        visit(root)
        return ordered
    }

    // MARK: - Macros (B-80)

    /// The platform a package macro is built in, as SwiftPM names it: the Mac that builds,
    /// since the compiler runs the macro.
    static let macroPlatform = "macos"

    /// Every package macro `root` uses: each macro target among its dependencies, and among
    /// theirs through any chain of other targets, as SwiftPM hands a target every macro in
    /// its recursive dependencies — a module declaring a macro is no use to an importer that
    /// cannot expand it. Not through a macro: what a macro depends on is linked into its
    /// executable and runs there. Encounter order, each once.
    private func collectReachableMacroTargets(root: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        var ordered: [SPMTarget] = []
        var visited = Set<String>([root.name])

        func visit(_ target: SPMTarget) {
            for dependency in target.dependencies {
                for dependencyTarget in dependency.targetName.map({ dependencyTargets(named: $0, from: root, lookupAll: lookupAll) }) ?? []
                where visited.insert(dependencyTarget.name).inserted {
                    if dependencyTarget.isMacro {
                        ordered.append(dependencyTarget)
                        continue
                    }
                    visit(dependencyTarget)
                }
            }
        }

        visit(root)
        return ordered
    }

    /// `macroExecutable<Target>()`: one macro's executable, what each compile using it loads.
    private func macroExecutableFuncName(for targetName: String) -> String {
        "macroExecutable\(sanitizedIdentifier(targetName))"
    }

    /// The executable wire a compile of `target` takes for every macro it uses, keyed by
    /// the macro's module, which is the name the compiler asks the executable for.
    private func macroExecutableWires(target: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [String] {
        collectReachableMacroTargets(root: target, lookupAll: lookupAll).map {
            "            '\($0.moduleName)': \(macroExecutableFuncName(for: $0.name))().output"
        }
    }

    /// The funcs building every macro `targets` use, each func once across the formula,
    /// in an order that defines each before what names it. A macro in a build for another
    /// platform than the Mac is not built and is collected in `unbuilt` instead, by
    /// `<package folder>/<target>`, for the conversion to name.
    private func macroExecutableFuncDefs(reachedFrom targets: [SPMTarget],
                                         packageFolder: String,
                                         platform: String?,
                                         lookupAll: (String) -> [SPMTarget],
                                         compiledForTesting: Set<String> = [],
                                         emittedFuncs: inout Set<String>,
                                         unbuilt: inout [String: MacroForAnotherPlatform],
                                         explicitModules: Bool) throws -> [String] {
        var blocks: [String] = []
        for target in targets {
            for macro in collectReachableMacroTargets(root: target, lookupAll: lookupAll) {
                guard platform == Self.macroPlatform else {
                    let package = macro.packageName ?? ""
                    unbuilt["\(macro.overridePackageFolder ?? packageFolder)/\(macro.name)"] =
                        MacroForAnotherPlatform(package: package, target: macro.name)
                    continue
                }
                blocks += try macroExecutableFuncDefs(macro: macro, packageFolder: packageFolder, platform: platform,
                                                      lookupAll: lookupAll, compiledForTesting: compiledForTesting,
                                                      emittedFuncs: &emittedFuncs, explicitModules: explicitModules)
            }
        }
        return blocks
    }

    /// The funcs building one macro: the compile of every Swift target it reaches, its own
    /// included, which is compiled as a library is — `-parse-as-library`, its `@main` the
    /// compiler plugin's entry; the C targets among them through the clang nodes, as a
    /// product's are; and the link of all their objects into an executable,
    /// `macroExecutable<Target>()`. The executable is a value of the graph, not a product:
    /// nothing publishes it, and a changed macro reaches the compiles that load it and
    /// nothing else. swift-syntax, which a macro links, is an ordinary dependency here,
    /// compiled as its targets are for anything else.
    ///
    /// Linked with the build's own linker settings, which are the Mac's in a build for
    /// macOS, the only one a macro is built in (`macroPlatform`). A target the tests reach
    /// is compiled as the products and the tests compile it (`compiledForTesting`): one
    /// func of a name is one compile, whichever part of the formula writes it first.
    private func macroExecutableFuncDefs(macro: SPMTarget,
                                         packageFolder: String,
                                         platform: String?,
                                         lookupAll: (String) -> [SPMTarget],
                                         compiledForTesting: Set<String>,
                                         emittedFuncs: inout Set<String>,
                                         explicitModules: Bool) throws -> [String] {
        let executableFunc = macroExecutableFuncName(for: macro.name)
        guard emittedFuncs.insert(executableFunc).inserted else {
            return []
        }
        let swiftTargets    = collectTransitiveTargets(root: macro, lookupAll: lookupAll)
        let clangTargets    = collectTransitiveClangTargets(root: macro, lookupAll: lookupAll)
        let systemLibraries = collectTransitiveSystemLibraries(root: macro, lookupAll: lookupAll)

        var blocks: [String] = []
        for target in clangTargets where emittedFuncs.insert(headerTreeFuncName(for: target.name)).inserted {
            blocks.append(headerTreeFuncDef(target: target, packageFolder: packageFolder))
        }
        for target in swiftTargets where emittedFuncs.insert(compilerFuncName(for: target.name)).inserted {
            blocks.append(try buildFuncDef(target: target, packageFolder: packageFolder, platform: platform, lookupAll: lookupAll,
                                           literals: Self.testingLiterals(for: target, compiledForTesting: compiledForTesting)))
        }
        for target in swiftTargets where emittedFuncs.insert(assetCatalogFuncName(for: target.name)).inserted {
            if let assets = assetCatalogFuncDef(target: target, rootPackageFolder: packageFolder) {
                blocks.append(assets)
            }
        }
        for target in clangTargets where emittedFuncs.insert(preprocessorFuncName(for: target.name)).inserted {
            blocks += buildPreprocessorFuncDef(target: target, packageFolder: packageFolder, lookupAll: lookupAll)
        }

        let linkerConfig = Self.configurationExpression(
            namespace: SwiftLinkerConfiguration.settingNamespace,
            packageFolder: buildRoot(defaultingTo: packageFolder),
            literals: ["linkage": SwiftLinkage.executable.rawValue, "outputName": macro.moduleName])
        var objectWires: [String] = []
        for target in clangTargets {
            objectWires += clangObjectEntries(target: target, packageFolder: packageFolder, lookupAll: lookupAll,
                                              explicitModules: explicitModules)
        }
        var linkerArgs = "        configuration: ['config': \(linkerConfig)]"
        if !objectWires.isEmpty {
            linkerArgs += ",\n        input: [\n" + objectWires.joined(separator: ",\n") + "\n        ]"
        }
        if !swiftTargets.isEmpty {
            linkerArgs += ",\n        objectTrees: [\n" + swiftTargets.map {
                "            '\($0.name)': \(compilerFuncName(for: $0.name))().objects"
            }.joined(separator: ",\n") + "\n        ]"
        }
        if !systemLibraries.isEmpty {
            let folderWires = systemLibraries.map { systemLibrary in
                let folder = systemLibrary.folder(in: systemLibrary.overridePackageFolder ?? packageFolder)
                return "            '\(systemLibrary.name)': Folder(path: '\(folder)').manifest"
            }
            linkerArgs += ",\n        libraryFolders: [\n" + folderWires.joined(separator: ",\n") + "\n        ]"
        }
        let requirements = (swiftTargets + clangTargets).reduce(LinkRequirements.none) { union, target in
            union.union(target.linkRequirements(platform: platform))
        }
        if !requirements.isEmpty {
            let literals = requirements.properties.sorted { $0.key < $1.key }
                                                  .map { "\($0.key): '\($0.value)'" }
                                                  .joined(separator: ", ")
            linkerArgs += ",\n        linkRequirements: ['\(macro.name)': SettingsLiteral(\(literals)).output]"
        }
        blocks.append("func \(executableFunc)() =\n    SwiftLinker(\n" + linkerArgs + "\n    )")
        return blocks
    }

    /// A package macro a product reaches in a build for another platform than the Mac.
    struct MacroForAnotherPlatform: Equatable {
        let package: String
        let target:  String
    }

    /// Whether a file in a package's folder is one of its manifests, as SwiftPM tells them:
    /// `Package.swift`, or a version-specific `Package@swift-5.9.swift`.
    static func isManifestFileName(_ name: String) -> Bool {
        name == "Package.swift" || (name.hasPrefix("Package@") && name.hasSuffix(".swift"))
    }

    /// SwiftPM's `c99name`: `semel-clang` is the module `semel_clang`, `3d-kit` is `_3d_kit`.
    static func c99Identifier(_ name: String) -> String {
        var identifier = String(name.map { character -> Character in
            character.isASCII && (character.isLetter || character.isNumber || character == "_") ? character : "_"
        })
        if let first = identifier.first, first.isNumber {
            identifier = "_" + identifier
        }
        return identifier
    }

    /// What SwiftPM defines for every target of a package: `-D SWIFT_PACKAGE` for Swift,
    /// `-DSWIFT_PACKAGE=1` for C, which code tells a package build from an Xcode one by.
    static let swiftPackageCondition = "SWIFT_PACKAGE"

    // "MyTarget-A" → "compilerMyTarget_A"  (must be a valid formula identifier)
    private func compilerFuncName(for targetName: String) -> String {
        "compiler\(sanitizedIdentifier(targetName))"
    }

    /// What enables testing in a compile: the arguments literal, as Xcode's emitter states it.
    private static let testingArgumentsKey = "arguments"
    private static let testingArguments    = "-enable-testing"

    /// The literals of a compile `compiledForTesting` names: testing enabled, for the tests'
    /// `@testable import`, and the module's call graph asked for, for the test walk — the
    /// same compile the tests of a release build get from `testableCompiler<Target>()`.
    private static func testingLiterals(for target: SPMTarget, compiledForTesting: Set<String>) -> [String: String] {
        guard compiledForTesting.contains(target.name) else {
            return [:]
        }
        return [testingArgumentsKey: testingArguments, SwiftCompilerConfiguration.callGraphKey: "true"]
    }

    /// The compiler func of `targetName` in a build whose `testable` targets are compiled
    /// with testing enabled: `testableCompiler<Target>()` for one of them, a prefix no
    /// target's own compiler func can have; the product's compiler func for any other.
    private func compilerFuncName(for targetName: String, testable: Set<String>) -> String {
        testable.contains(targetName) ? "testableCompiler\(sanitizedIdentifier(targetName))" : compilerFuncName(for: targetName)
    }

    private func preprocessorFuncName(for targetName: String) -> String {
        "preprocess\(sanitizedIdentifier(targetName))"
    }

    /// The preprocessor of the bundle accessor SwiftPM generates for a target (B-55 item 8).
    private func accessorPreprocessorFuncName(for targetName: String) -> String {
        "preprocessBundleAccessor\(sanitizedIdentifier(targetName))"
    }

    private func assetCatalogFuncName(for targetName: String) -> String {
        "assets\(sanitizedIdentifier(targetName))"
    }

    private func headerTreeFuncName(for targetName: String) -> String {
        "headers\(sanitizedIdentifier(targetName))"
    }

    /// A C target's header tree on a module-tree port, keyed by the target's name.
    private func headerTreeWire(for targetName: String) -> String {
        "'\(targetName)': \(headerTreeFuncName(for: targetName))().files"
    }

    /// The sandbox folder a preprocessor lays the Swift targets' Objective-C interfaces
    /// under, one folder each, an `-I` each.
    static let objectiveCInterfacesFolder = "swift-interfaces"

    /// `<Module>-Swift.h`, the name SwiftPM gives a Swift target's Objective-C interface.
    private static func objectiveCInterfaceName(of target: SPMTarget) -> String {
        "\(target.moduleName)-Swift.h"
    }

    /// A Swift target's Objective-C interface and the map SwiftPM writes over it, as a tree,
    /// below `folder` (none for ""): what an Objective-C `@import FirebaseCoreInternal;`
    /// loads (B-77 item 4).
    private func objectiveCInterfaceTree(of target: SPMTarget, under folder: String) -> String {
        let header = Self.objectiveCInterfaceName(of: target)
        let prefix = folder.isEmpty ? "" : "\(folder)/"
        return "TreeBuilder(input: ['\(prefix)\(header)': \(compilerFuncName(for: target.name))().objectiveCHeader, "
             + "'\(prefix)\(PackageClangTarget.moduleMapFileName)': "
             + "ModuleMapWriter(moduleName: '\(target.moduleName)', umbrellaHeader: '\(header)').output]).files"
    }

    /// The `ModuleMapWriter` for the map SwiftPM writes for a C target, nil for one whose
    /// public headers carry their own or that has no module.
    private func generatedModuleMap(of target: SPMTarget) -> String? {
        switch target.clangInfo?.moduleMap {
        case .umbrellaHeader(let header)?: return "ModuleMapWriter(moduleName: '\(target.moduleName)', umbrellaHeader: '\(header)').output"
        case .umbrellaDirectory?:          return "ModuleMapWriter(moduleName: '\(target.moduleName)', umbrellaDirectory: '.').output"
        case .provided?, nil:              return nil
        }
    }

    /// Every Swift target `root` reaches through its dependencies, whether through C
    /// targets or Swift ones, in encounter order: what an Objective-C target may import.
    private func collectSwiftTargetsReachedThroughClang(root: SPMTarget, lookupAll: (String) -> [SPMTarget]) -> [SPMTarget] {
        var found: [SPMTarget] = []
        var visited = Set<String>([root.name])
        var pending = [root]
        while let current = pending.popLast() {
            for dependency in current.dependencies {
                guard let name = dependency.targetName else {
                    continue
                }
                for reached in dependencyTargets(named: name, from: root, lookupAll: lookupAll) where !reached.isSystemLibrary && !reached.isMacro && !reached.isBinary
                && visited.insert(reached.name).inserted {
                    if !reached.isClangTarget {
                        found.append(reached)
                    }
                    pending.append(reached)
                }
            }
        }
        return found
    }

    private func sliceFuncName(for targetName: String) -> String {
        "slice\(sanitizedIdentifier(targetName))"
    }

    /// A binary target's static library headers on a module-tree port, under the target's
    /// name as a C target's are; empty for a framework slice.
    private func binaryHeadersWire(for targetName: String) -> String {
        "'\(targetName)': TreeMerger(under: '\(targetName)', input: ['headers': \(sliceFuncName(for: targetName))().headers]).files"
    }

    // MARK: - Binary targets (B-77)

    /// The node choosing one binary target's slice for the platform being built, as a func
    /// the product funcs and the compilers of what reaches it name a port of. The platform
    /// is the Swift linker's settings' — the SDK and the triple the product is linked for —
    /// so the formula says nothing about it and one formula serves every platform.
    private func sliceFuncDef(target: SPMTarget, xcframework: String, rootPackageFolder: String) -> String {
        let configuration = Self.configurationExpression(namespace: SwiftLinkerConfiguration.settingNamespace,
                                                         packageFolder: buildRoot(defaultingTo: rootPackageFolder),
                                                         literals: [:])
        return "func \(sliceFuncName(for: target.name))() =\n" +
               "    XCFrameworkSliceSelector(\n" +
               "        path: '\(xcframework)',\n" +
               "        configuration: ['config': \(configuration)],\n" +
               "        infoPlist: ['Info.plist': StaticFile(path: '\(xcframework)/Info.plist').output]\n" +
               "    )"
    }

    // MARK: - Rust crates (B-172)

    /// The nodes a binary target its package's `semel.rust` declares a crate is built by,
    /// named by the formula as the toolchain registers them: this package does not depend
    /// on SemelRust.
    static let cargoLibraryNode = "CargoLibrary"
    static let uniffiBindgenNode = "UniffiBindgen"
    static let cargoNamespace = "rust.cargo"
    /// Where `semel-swift prepare` vendors the crates every crate of the build depends on,
    /// under the root's `Dependencies`.
    static let cargoVendorFolderName = "Cargo"
    /// What cargo checks a vendored crate's files against, one in each crate's folder.
    static let cargoChecksumFileName = ".cargo-checksum.json"

    private func bindingsFuncName(for targetName: String) -> String {
        "bindings\(sanitizedIdentifier(targetName))"
    }

    /// The crate's library in the slice selector's place, under the slice's func name, so
    /// whatever links or imports the target is wired as it would be to a slice; and before
    /// it, when the crate generates UniFFI bindings, the node that generates them, whose
    /// headers the library publishes and whose Swift the target holding `swiftBindings`
    /// compiles (`generatedSwift`).
    private func crateFuncDefs(target: SPMTarget, crate: RustCrateDeclaration, packageFolder: String,
                               rootPackageFolder: String) -> [String] {
        let root = buildRoot(defaultingTo: rootPackageFolder)
        let crateFolder = "\(packageFolder)/\(crate.crate)"
        let vendorFolder = "\(root)/\(Self.dependenciesFolderName)/\(Self.cargoVendorFolderName)"
        let crateWires = crate.sources.map { source in
            source.isFolder
                ? "        {f: '\(crateFolder)/\(source.path)/**'} \"%%f%%\": StaticFile(path: f).output"
                : "        '\(crateFolder)/\(source.path)': StaticFile(path: '\(crateFolder)/\(source.path)').output"
        }.joined(separator: ",\n")
        let folders = "    crateFolder: '\(crateFolder)',\n    vendorFolder: '\(vendorFolder)',\n"
        // `**` passes over dot-named files (B-77 item 5), and cargo refuses a vendored crate
        // without its `.cargo-checksum.json`, so each crate's is named by its own pattern;
        // prepare's lock on the folder is what has them pushed.
        let files = "    crate: [\n\(crateWires)\n    ],\n" +
                    "    vendor: [\n        {f: '\(vendorFolder)/**'} \"%%f%%\": StaticFile(path: f).output,\n" +
                    "        {f: '\(vendorFolder)/*/\(Self.cargoChecksumFileName)'} \"%%f%%\": StaticFile(path: f).output\n    ]"
        var blocks: [String] = []
        var headers = ""
        if let bindgen = crate.bindgen {
            var literals = ["library": crate.library, "bindgen": bindgen]
            if !crate.bindgenFeatures.isEmpty {
                literals["features"] = crate.bindgenFeatures.joined(separator: ",")
            }
            let configuration = Self.configurationExpression(namespace: Self.cargoNamespace, packageFolder: root, literals: literals)
            blocks.append("func \(bindingsFuncName(for: target.name))() =\n    \(Self.uniffiBindgenNode)(\n" + folders +
                          "    configuration: ['config': \(configuration)],\n" + files + "\n    )")
            headers = ",\n    headers: ['headers': \(bindingsFuncName(for: target.name))().headers]"
        }
        let configuration = Self.configurationExpression(namespace: Self.cargoNamespace, packageFolder: root,
                                                         literals: ["library": crate.library])
        let platform = Self.configurationExpression(namespace: SwiftLinkerConfiguration.settingNamespace, packageFolder: root,
                                                    literals: [:])
        blocks.append("func \(sliceFuncName(for: target.name))() =\n    \(Self.cargoLibraryNode)(\n" + folders +
                      "    configuration: ['config': \(configuration)],\n    platform: ['config': \(platform)],\n" + files +
                      headers + "\n    )")
        return blocks
    }

    /// The Swift a crate's bindings add to the target whose folder holds `swiftBindings`,
    /// as `inputExtraSourceFiles` wires, and the folder, relative to the target's, that the
    /// target's own sources leave out: what a script generated there before is the same
    /// file, and compiled twice its declarations would clash.
    private func generatedSwift(for target: SPMTarget, packageFolder: String,
                                binaryArtifacts: [String: BinaryArtifactLocation]) -> (wires: [String], excluded: [String]) {
        let targetFolder = target.folder(in: target.overridePackageFolder ?? packageFolder)
        var wires: [String] = []
        var excluded: [String] = []
        for (_, location) in binaryArtifacts.sorted(by: { $0.key < $1.key }) {
            guard case .crate(let cratePackage, let crate) = location, crate.bindgen != nil,
                  let bindings = crate.swiftBindings else {
                continue
            }
            let bindingsFolder = "\(cratePackage)/\(bindings)"
            guard bindingsFolder.hasPrefix(targetFolder + "/") else {
                continue
            }
            wires.append("            '\(crate.library).swift': \(bindingsFuncName(for: crate.binaryTarget))().swift")
            excluded.append(String(bindingsFolder.dropFirst(targetFolder.count + 1)))
        }
        return (wires, excluded)
    }

    private func sanitizedIdentifier(_ name: String) -> String {
        FormulaIdentifier.sanitized(name)
    }

    // MARK: - C targets (B-54, B-55)

    /// The folder holding a C target's public headers and its module map: the manifest's
    /// `publicHeadersPath`, or SwiftPM's `include`, when it exists; else the target folder.
    private func headerFolder(of target: SPMTarget, packageFolder: String) -> String {
        let folder = target.folder(in: target.overridePackageFolder ?? packageFolder)
        return PackageClangTarget.joined(folder, target.clangInfo?.publicHeadersPath ?? "")
    }

    /// What a C target with Objective-C in it tells both clang stages, as SwiftPM builds such
    /// a target (B-77): `modules` and `objectiveCARC`, and for the preprocessor the module
    /// the sources belong to, so its own headers stay text. Settings rather than flags,
    /// because the node decides per file what each means — ARC for Objective-C and
    /// Objective-C++, modules for Objective-C alone (`ClangLanguageFeatures`) — and
    /// literals, because like `moduleName` on the Swift side they say what the target is: a
    /// config file turning ARC off would make ARC code leak.
    ///
    /// Only a target with Objective-C, where SwiftPM enables modules for every C-family
    /// target but C++: split from its compile, a preprocessor with modules hands on text
    /// that imports again what it already expanded (B-55's residual 11).
    private func objectiveCLiterals(target: SPMTarget, includingModuleName: Bool) -> [String: String] {
        guard target.clangInfo?.hasObjectiveC == true else {
            return [:]
        }
        var literals = ["modules": "true", "objectiveCARC": "true"]
        if includingModuleName {
            literals["moduleName"] = target.moduleName
        }
        return literals
    }

    /// A C target's headers as the tree a Swift target importing it is given, under the
    /// target's name at their paths in its folder, with the module map in the public-headers
    /// folder — its own, or the one SwiftPM would write, from a `ModuleMapWriter` (B-55).
    /// The compiler puts every folder of the tree that holds a module map on its import
    /// path, which is the public-headers folder alone. Listed file by file rather than
    /// walked: the tree leaves out what `exclude:` names, and the converter already has the
    /// listing and runs again when it changes.
    ///
    /// ISSUE: a path holding a quote ends the formula's string, the limit every path here has.
    private func headerTreeFuncDef(target: SPMTarget, packageFolder: String) -> String {
        let folder = target.folder(in: target.overridePackageFolder ?? packageFolder)
        let clangInfo = target.clangInfo
        var entries = (clangInfo?.headerFiles ?? []).map { relative in
            "        '\(target.name)/\(relative)': StaticFile(path: '\(folder)/\(relative)').output"
        }
        if let publicHeaders = clangInfo?.publicHeadersPath, let moduleMap = clangInfo?.moduleMap {
            let mapPath = PackageClangTarget.joined(PackageClangTarget.joined(target.name, publicHeaders),
                                                    PackageClangTarget.moduleMapFileName)
            let umbrella: String? = switch moduleMap {
                case .provided:                    nil
                case .umbrellaHeader(let header):  "umbrellaHeader: '\(header)'"
                case .umbrellaDirectory:           "umbrellaDirectory: '.'"
            }
            if let umbrella {
                entries.append("        '\(mapPath)': ModuleMapWriter(moduleName: '\(target.moduleName)', \(umbrella)).output")
            }
        }
        return "func \(headerTreeFuncName(for: target.name))() =\n" +
               "    TreeBuilder(input: [" + (entries.isEmpty ? "" : "\n" + entries.sorted().joined(separator: ",\n") + "\n    ") + "]).files"
    }

    /// The preprocessor for one C target, as a func over the source path, the way the
    /// hand-written C formulas write it. Header folders: the target's own folder, its
    /// public headers, its `.headerSearchPath` folders, and the public headers of every C
    /// target it reaches — which is what SwiftPM puts on its search path. The preprocessor walks each folder to the bottom,
    /// so a header in a subfolder is where an `#include` beside it, or one under a search
    /// path, looks for it. The include finder is not used: these targets include by search
    /// path (`#include <parser.h>`), which it cannot resolve.
    ///
    /// The target's `.define` settings are the preprocessor's `defines`, after
    /// `SWIFT_PACKAGE=1`, which SwiftPM defines for every C target, a key of their
    /// own rather than `arguments`: a literal replaces the key it names in the settings it
    /// is laid over, so a define carried as `arguments` would drop the project's own
    /// `clang.preprocessor.arguments` for every target that has one. The compiler gets
    /// none: it reads preprocessed text, where no macro is left to define.
    ///
    /// ISSUE: a define whose value holds a comma splits in two, and one holding a quote
    /// ends the formula's string — the limit `sourcePaths` has on the Swift side.
    private func buildPreprocessorFuncDef(target: SPMTarget,
                                          packageFolder: String,
                                          lookupAll: (String) -> [SPMTarget]) -> [String] {
        let folder = target.folder(in: target.overridePackageFolder ?? packageFolder)
        var folders = [folder]
        let ownHeaders = headerFolder(of: target, packageFolder: packageFolder)
        if ownHeaders != folder {
            folders.append(ownHeaders)
        }
        for searchFolder in target.clangInfo?.headerSearchPaths ?? [] where !folders.contains(searchFolder) {
            folders.append(searchFolder)
        }
        for dependency in collectTransitiveClangTargets(root: target, lookupAll: lookupAll) {
            let dependencyHeaders = headerFolder(of: dependency, packageFolder: packageFolder)
            if !folders.contains(dependencyHeaders) { folders.append(dependencyHeaders) }
        }
        let folderWires = folders.map { "            '\($0)': Folder(path: '\($0)').manifest" }

        // With modules, the maps SwiftPM writes for the C targets the source reaches, its own
        // among them, laid in their public-headers folders where the files are, so an
        // `@import FirebaseCore;` finds the module the headers belong to; and the Objective-C
        // interface of each Swift target it reaches, under a map of its own (B-77 item 4).
        var headerTrees: [String] = []
        if target.clangInfo?.hasObjectiveC == true {
            for reached in [target] + collectTransitiveClangTargets(root: target, lookupAll: lookupAll) {
                guard let map = generatedModuleMap(of: reached) else {
                    continue
                }
                let publicFolder = headerFolder(of: reached, packageFolder: packageFolder)
                headerTrees.append("            '\(publicFolder)': TreeBuilder(input: ['\(PackageClangTarget.moduleMapFileName)': \(map)]).files")
            }
            for swiftTarget in collectSwiftTargetsReachedThroughClang(root: target, lookupAll: lookupAll) {
                headerTrees.append("            '\(Self.objectiveCInterfacesFolder)/\(swiftTarget.moduleName)': "
                                   + objectiveCInterfaceTree(of: swiftTarget, under: ""))
            }
        }

        var literals = objectiveCLiterals(target: target, includingModuleName: true)
        literals["defines"] = (["\(Self.swiftPackageCondition)=1"] + target.cDefines).joined(separator: ",")
        // A search path above the target's folder, the package's root, is searched for its
        // headers alone: the root of a package Firebase's size holds thousands of files, each
        // a wire on every preprocess (B-77 item 4).
        let headersOnly = (target.clangInfo?.headerSearchPaths ?? []).filter { PackageResources.isAtOrUnder(folder, $0) && $0 != folder }
        if !headersOnly.isEmpty {
            literals["headersOnlyFolders"] = headersOnly.joined(separator: ",")
        }
        if (try? isReleaseBuild) == true {
            literals.merge(Self.releaseClangPreprocess) { _, release in release }
        }
        let configExpr = Self.configurationExpression(namespace: Self.clangPreprocessorNamespace,
                                                      packageFolder: buildRoot(defaultingTo: packageFolder),
                                                      literals: literals)
        let accessor = resourceBundleAccessor(of: target, packageFolder: packageFolder)
        func preprocessor(input: String) -> String {
            "    ClangPreprocessor(\n" +
            "        configuration: ['config': \(configExpr)],\n" +
            "        input: [\(input)],\n" +
            "        headerFolders: [\n" + folderWires.joined(separator: ",\n") + "\n        ]" +
            (accessor.map { ",\n        prefixHeader: ['\($0.headerPath)': \($0.writer).\(ResourceBundleAccessorWriter.headerPort)]" } ?? "") +
            (headerTrees.isEmpty ? "" : ",\n        headerTrees: [\n" + headerTrees.joined(separator: ",\n") + "\n        ]") +
            "\n    )"
        }
        var blocks = ["func \(preprocessorFuncName(for: target.name))(path) =\n" + preprocessor(input: "path: StaticFile(path: path)")]
        if let accessor {
            blocks.append("func \(accessorPreprocessorFuncName(for: target.name))() =\n"
                          + preprocessor(input: "'\(accessor.sourcePath)': \(accessor.writer).\(ResourceBundleAccessorWriter.sourcePort)"))
        }
        return blocks
    }

    /// The bundle accessor SwiftPM generates for a C-family target with resources and
    /// Objective-C sources, nil for any other target (B-55 item 8): the writer of its two
    /// files, and the paths they are given among the target's inputs.
    ///
    /// The paths are under `.DerivedSources` at the input root, after SwiftPM's
    /// `DerivedSources`, at the target folder's path below it, so each target's are its own.
    /// Never inside the target's folder: a target whose public headers are its folder
    /// (`publicHeadersPath: "."`, FirebaseCoreExtension) has that folder as its module's
    /// umbrella directory, which takes in every header below it, hidden folders included.
    /// An accessor header in the module, forced in with `-include`, is one `clang -E` closes
    /// without opening, and no compile of that text succeeds (B-165). SwiftPM keeps its
    /// derived sources in its build folder, outside every target, which has the same effect.
    /// Nothing pushes the paths, the writer's outputs being the only values the wires carry.
    /// The header is the preprocessor's `prefixHeader` for every source of the target, the
    /// accessor's own among them, so a change to it is a changed input of each.
    private func resourceBundleAccessor(of target: SPMTarget,
                                        packageFolder: String) -> (writer: String, headerPath: String, sourcePath: String)? {
        guard target.clangInfo?.hasObjectiveC == true, !target.resources.isEmpty else {
            return nil
        }
        let targetFolder = Path(target.folder(in: target.overridePackageFolder ?? packageFolder))
        let belowRoot    = targetFolder.firstComponent == FileSystemName.input ? Array(targetFolder.segments.dropFirst())
                                                                               : targetFolder.segments
        let derived      = Path(segments: [FileSystemName.input, Self.derivedSourcesFolderName] + belowRoot)
        let writer = "ResourceBundleAccessorWriter(bundleName: '\(target.resourceBundleName)', moduleName: '\(target.moduleName)')"
        return (writer,
                derived.appending(ResourceBundleAccessorWriter.headerFileName).string,
                derived.appending(ResourceBundleAccessorWriter.sourceFileName).string)
    }

    /// The folder at the input root the files SwiftPM derives for a C target are placed
    /// under, at the target folder's path.
    static let derivedSourcesFolderName = ".DerivedSources"

    /// The linker's object entries for one C target: one for-each over the target's
    /// sources at any depth — a `**/*.<ext>` per extension its tree holds — less what its
    /// `exclude:` names, compiling each preprocessed file. The patterns are plain strings,
    /// so the generated text needs no path literal.
    ///
    /// An Objective-C target is built with modules, and its preprocessed text imports the
    /// C targets it reaches as modules where their public headers carry a module map —
    /// Firebase's `#import <FBLPromises/FBLPromises.h>` becomes `#pragma clang module
    /// import FBLPromises`. So its compiler is given those targets' header trees, the
    /// shape a Swift importer takes, on `moduleTrees`, from which it loads them again
    /// (B-77 item 4) — unless `explicitModules`, when it loads the `.pcm` files its
    /// preprocessor built and nothing else, and is given no tree at all, so no header of
    /// them is in its sandbox or its key (#276).
    private func clangObjectEntries(target: SPMTarget, packageFolder: String,
                                    lookupAll: (String) -> [SPMTarget], explicitModules: Bool) -> [String] {
        guard let clangInfo = target.clangInfo else {
            return []
        }
        let folder = target.folder(in: target.overridePackageFolder ?? packageFolder)
        // With modules the compile builds what the text imports again, under the target's
        // defines, which it is given as the preprocessor is (B-77 item 4).
        var compilerLiterals = objectiveCLiterals(target: target, includingModuleName: false)
        if clangInfo.hasObjectiveC {
            compilerLiterals["defines"] = (["\(Self.swiftPackageCondition)=1"] + target.cDefines).joined(separator: ",")
        }
        if (try? isReleaseBuild) == true {
            compilerLiterals.merge(Self.releaseClangCompile) { _, release in release }
        }
        let configExpr = Self.configurationExpression(namespace: Self.clangCompilerNamespace,
                                                      packageFolder: buildRoot(defaultingTo: packageFolder),
                                                      literals: compilerLiterals)
        func quoted(_ relative: String) -> String { "'\(folder)/\(relative)'" }
        func items(_ patterns: [String]) -> String {
            var items = patterns.map(quoted).joined(separator: ", ")
            if !clangInfo.excludedPatterns.isEmpty {
                items += " except " + clangInfo.excludedPatterns.map(quoted).joined(separator: ", ")
            }
            return items
        }
        var moduleTrees = ""
        if clangInfo.hasObjectiveC, !explicitModules {
            let modules = collectTransitiveClangTargets(root: target, lookupAll: lookupAll)
                .filter { $0.clangInfo?.moduleMap != nil }
                .map { headerTreeWire(for: $0.name) }
                + collectSwiftTargetsReachedThroughClang(root: target, lookupAll: lookupAll).map {
                    "'\($0.name) interface': " + objectiveCInterfaceTree(of: $0, under: $0.moduleName)
                }
            moduleTrees = modules.isEmpty ? "" : ", moduleTrees: [" + modules.joined(separator: ", ") + "]"
        }
        // What the preprocessor made of the source's modules, which the compile loads again:
        // the `.pcm` files it built with `explicitModules`, the empty file otherwise (#276).
        func precompiledModules(_ preprocessor: String) -> String {
            clangInfo.hasObjectiveC ? ", precompiledModules: ['modules': \(preprocessor).precompiledModules]" : ""
        }
        var entries: [String] = []
        if !clangInfo.sourcePatterns.isEmpty {
            let preprocessor = "\(preprocessorFuncName(for: target.name))(path: f)"
            entries.append("        {f: \(items(clangInfo.sourcePatterns))} \"%%f%%.o\": ClangCompiler(" +
                           "configuration: ['config': \(configExpr)], " +
                           "input: [\"%%f%%.p\": \(preprocessor)]\(moduleTrees)\(precompiledModules(preprocessor)))")
        }
        // A `.s` has no preprocessing phase, so the compiler takes the file itself (B-55).
        if !clangInfo.assemblyPatterns.isEmpty {
            entries.append("        {f: \(items(clangInfo.assemblyPatterns))} \"%%f%%.o\": ClangCompiler(" +
                           "configuration: ['config': \(configExpr)], " +
                           "input: [\"%%f%%\": StaticFile(path: f)])")
        }
        // The bundle accessor SwiftPM generates is one more Objective-C source of the target.
        if let accessor = resourceBundleAccessor(of: target, packageFolder: packageFolder) {
            let preprocessor = "\(accessorPreprocessorFuncName(for: target.name))()"
            entries.append("        '\(accessor.sourcePath).o': ClangCompiler(" +
                           "configuration: ['config': \(configExpr)], " +
                           "input: ['\(accessor.sourcePath).p': \(preprocessor)]\(moduleTrees)\(precompiledModules(preprocessor)))")
        }
        return entries
    }

    // Emits a zero-parameter func definition for one compiler node.
    // For external targets, `overridePackageFolder` replaces `packageFolder` as
    // the root from which `sourcesRelativePath` is resolved.
    private func buildFuncDef(target: SPMTarget,
                              packageFolder: String,
                              platform: String?,
                              lookupAll: (String) -> [SPMTarget],
                              binaryTargets: [SPMTarget] = [],
                              generatedSwift: (wires: [String], excluded: [String]) = ([], []),
                              writesObjectiveCInterface: Bool = false,
                              testable: Set<String> = [],
                              literals: [String: String] = [:]) throws -> String {
        let pkgRoot     = target.overridePackageFolder ?? packageFolder
        let sourcesPath = target.folder(in: pkgRoot)
        // moduleName is what makes a target itself, and a config file must not be able to
        // rename it -- so it is a literal property, which is what makes it win over the file.
        var derived = literals.merging(["moduleName": target.moduleName]) { _, own in own }
        // Compiled for a test bundle's `@testable import` (B-172): what makes the target that
        // compile rather than the product's, so a literal, as Xcode's emitter states it.
        if testable.contains(target.name) {
            derived[Self.testingArgumentsKey] = Self.testingArguments
        }
        // The Objective-C interface an Objective-C target that reaches this one imports,
        // under the name SwiftPM gives it (B-77 item 4).
        if writesObjectiveCInterface {
            derived["objectiveCHeaderName"] = Self.objectiveCInterfaceName(of: target)
        }
        if target.type == "executable" {
            derived["parseAsLibrary"] = "false"
        }
        // A target with resources compiles with the `Bundle.module` accessor SwiftPM
        // would generate, naming the bundle `resourceBundleFuncDef` builds (B-77).
        if !target.resources.isEmpty {
            derived["resourceBundleName"] = target.resourceBundleName
        }
        // Like moduleName, facts about the target: dropped, the code compiles in another
        // mode, or with another meaning — `NonisolatedNonsendingByDefault` decides which
        // actor a `nonisolated` async method runs on, which a caller's module reads back
        // (B-77) — and a config file must not be able to change them.
        let swiftSettings = target.swiftCompilerSettings(platform: platform)
        if let languageMode = swiftSettings.languageMode ?? target.packageLanguageMode {
            derived["languageMode"] = languageMode
        }
        if !swiftSettings.upcomingFeatures.isEmpty {
            derived["upcomingFeatures"] = swiftSettings.upcomingFeatures.joined(separator: ",")
        }
        if !swiftSettings.experimentalFeatures.isEmpty {
            derived["experimentalFeatures"] = swiftSettings.experimentalFeatures.joined(separator: ",")
        }
        if let defaultIsolation = swiftSettings.defaultIsolation {
            derived["defaultIsolation"] = defaultIsolation
        }
        // SwiftPM defines `SWIFT_PACKAGE` for every target it compiles, and code branches
        // on it: GRDB 6 imports its `CSQLite` shims under it and the SDK's `SQLite3`
        // otherwise, which lacks them. And it names the package, so that a `package`
        // declaration is seen by the package's other targets.
        derived["defines"] = ([Self.swiftPackageCondition] + swiftSettings.defines + target.enabledTraits).joined(separator: ",")
        if let packageName = target.packageName {
            derived["packageName"] = Self.c99Identifier(packageName)
        }
        // A JSON list rather than comma-joined: a flag is free text, and may hold a comma.
        if !swiftSettings.unsafeFlags.isEmpty {
            derived["unsafeFlags"] = try SwiftCompilerConfiguration.encodedFlagList(swiftSettings.unsafeFlags)
        }
        // Comma-joined because a configuration value is one line of `key=value` and so
        // cannot hold a newline. A path containing a comma would break this, as would one
        // containing a quote — which the formula lexer has never handled for any value.
        if !target.sources.isEmpty {
            derived["sourcePaths"] = target.sources.joined(separator: ",")
        }
        if !(target.sourceExclusions + generatedSwift.excluded).isEmpty {
            derived["excludedPaths"] = (target.sourceExclusions + generatedSwift.excluded).joined(separator: ",")
        }
        if try isReleaseBuild {
            derived.merge(Self.releaseCodeGeneration) { _, release in release }
        }

        // The root package's own folder, not `pkgRoot`: configuration is a property of the
        // build, not of whichever package happens to be compiled, and a consuming project
        // cannot write a config file inside a vendored dependency it does not own.
        let configExpr = Self.configurationExpression(namespace: SwiftCompilerConfiguration.settingNamespace,
                                                      packageFolder: buildRoot(defaultingTo: packageFolder),
                                                      literals: derived)
        let folderExpr  = "Folder(path: '\(sourcesPath)').manifest"

        // Every transitively reachable Swift target, not just the direct dependencies.
        // A binary .swiftmodule records the modules it was built against, and swiftc must
        // load all of them to load it: compiling SemelCLI, which imports only
        // SemelCore, fails with "missing required modules: 'SemelDatabaseModels', 'GRDB'"
        // unless those are on its import path too.
        // And every Swift target reached through a C one: Firebase's `FirebaseSessions`
        // imports `FirebaseCoreInternal`, which it reaches through `FirebaseCore`, an
        // Objective-C target, as SwiftPM puts it on the import path (B-77 item 4).
        var reachedModules = collectTransitiveTargets(root: target, lookupAll: lookupAll)
        var reachedNames = Set(reachedModules.map(\.name))
        for swiftTarget in collectSwiftTargetsReachedThroughClang(root: target, lookupAll: lookupAll) {
            for reached in collectTransitiveTargets(root: swiftTarget, lookupAll: lookupAll) where reachedNames.insert(reached.name).inserted {
                reachedModules.append(reached)
            }
        }
        var moduleWires: [String] = []
        for depTarget in reachedModules
        where depTarget.name != target.name {
            // Named for the module, not the target: the compiler writes the wire's name
            // plus `.swiftmodule`, and swiftc looks for the file under the module's name.
            let fn = compilerFuncName(for: depTarget.name, testable: testable)
            moduleWires.append("            '\(depTarget.moduleName)': \(fn)().swiftmodule")
        }

        // System libraries, by contrast, must reach every target that imports them
        // *transitively*.  A .swiftmodule records the Clang modules it was built against,
        // so loading GRDB.swiftmodule without GRDBSQLite's module.modulemap on the import
        // path fails with "missing required module 'GRDBSQLite'" — in a target that never
        // names GRDBSQLite itself.
        var moduleMapFolderWires: [String] = []
        for systemLibrary in collectTransitiveSystemLibraries(root: target, lookupAll: lookupAll) {
            // Place the module.modulemap directory into the sandbox so swiftc can
            // resolve the system module.
            let depPkgRoot    = systemLibrary.overridePackageFolder ?? packageFolder
            let mapFolderPath = systemLibrary.folder(in: depPkgRoot)
            moduleMapFolderWires.append("            '\(systemLibrary.name)': Folder(path: '\(mapFolderPath)').manifest")
        }
        // A C target reached the same way is importable through its header tree, the module
        // map in it its own or the one SwiftPM would write (B-54, B-55): the same value a
        // product's module tree carries it in, so an app importing the product and a target
        // beside it in the package import one module.
        // A binary target reached the same way is its slice (B-77): a framework on the
        // framework search path, a static library's headers on the import path.
        let moduleTreeWires = collectTransitiveClangTargets(root: target, lookupAll: lookupAll).map {
            "            " + headerTreeWire(for: $0.name)
        } + binaryTargets.map {
            "            " + binaryHeadersWire(for: $0.name)
        }
        let frameworkTreeWires = binaryTargets.map {
            "            '\($0.name)': \(sliceFuncName(for: $0.name))().frameworks"
        }

        var args =
            "    configuration: ['config': \(configExpr)],\n" +
            "    inputFolder: ['folder0': \(folderExpr)]"
        if !moduleWires.isEmpty {
            args += ",\n    inputModules: [\n" + moduleWires.joined(separator: ",\n") + "\n    ]"
        }
        if !moduleTreeWires.isEmpty {
            args += ",\n    moduleTrees: [\n" + moduleTreeWires.joined(separator: ",\n") + "\n    ]"
        }
        if !frameworkTreeWires.isEmpty {
            args += ",\n    frameworkTrees: [\n" + frameworkTreeWires.joined(separator: ",\n") + "\n    ]"
        }
        if !moduleMapFolderWires.isEmpty {
            args += ",\n    inputModuleMapFolders: [\n" + moduleMapFolderWires.joined(separator: ",\n") + "\n    ]"
        }
        let macroWires = macroExecutableWires(target: target, lookupAll: lookupAll)
        if !macroWires.isEmpty {
            args += ",\n    macroExecutables: [\n" + macroWires.joined(separator: ",\n") + "\n    ]"
        }
        // The Swift actool writes for the target's catalogs, compiled with its sources as
        // Xcode compiles a package target's `GeneratedAssetSymbols.swift`.
        // And the Swift a crate's UniFFI bindings generate for the target (B-172).
        var extraSources = generatedSwift.wires
        if target.hasAssetCatalog {
            extraSources.insert("            '\(Self.assetSymbolsFile)': \(assetCatalogFuncName(for: target.name))().\(Self.assetSymbolsPort)",
                                at: 0)
        }
        if !extraSources.isEmpty {
            args += ",\n    \(SwiftCompiler.inputExtraSourceFiles): [\n" + extraSources.joined(separator: ",\n") + "\n    ]"
        }
        return "func \(compilerFuncName(for: target.name, testable: testable))() =\n    SwiftCompiler(\n\(args)\n    )"
    }

    /// The func carrying one target's resource bundle as a tree, every piece under
    /// `<Package>_<Target>.bundle/` (B-77): a catalog through the asset compiler, a string
    /// catalog through its compiler, a xib or a storyboard through ibtool, an `.lproj` or
    /// a copied folder as the folder it is,
    /// and every copied file in one tree. The Apple compilers select their settings from
    /// the root's config, as the Swift tools do. Three funcs: what the bundle holds, the
    /// bundle laid out flat, its `Info.plist` beside the resources, as Xcode lays it out on
    /// iOS, and as Xcode lays it out on the Mac, its resources in `Contents/Resources/`
    /// beside `Contents/Info.plist`; a consumer names the
    /// one its platform wants and the other is never made.
    private func resourceBundleFuncDefs(target: SPMTarget, rootPackageFolder: String) -> [String] {
        let pkgRoot      = target.overridePackageFolder ?? rootPackageFolder
        let targetFolder = target.folder(in: pkgRoot)
        let configRoot   = buildRoot(defaultingTo: rootPackageFolder)
        var wires: [String] = []
        var copiedFiles: [String] = []
        if target.hasAssetCatalog {
            wires.append("        'assets': \(assetCatalogFuncName(for: target.name))().files")
        }
        for (index, resource) in target.resources.enumerated() {
            let fullPath = PackageResources.fullPath(targetFolder: targetFolder, relative: resource.path)
            let name     = (resource.path as NSString).lastPathComponent
            switch resource.kind {
            case .assetCatalog:
                // Every catalog in one run, `assetCatalogFuncDef`.
                continue
            case .stringCatalog:
                let configuration = Self.configurationExpression(namespace: Self.stringCatalogCompilerNamespace,
                                                                 packageFolder: configRoot, literals: [:])
                wires.append("        'r\(index)': StringCatalogCompiler(configuration: ['config': \(configuration)], "
                           + "catalog: ['\(name)': StaticFile(path: '\(fullPath)').output]).files")
            case .interfaceBuilder:
                // Keyed by where the document lands, which is where ibtool writes what it
                // compiles; the deployment target, the devices and the SDK are the
                // platform's, from the config as the app's own documents take them, and a
                // class the document names is looked up in this target's module.
                let configuration = Self.configurationExpression(namespace: Self.ibToolCompilerNamespace,
                                                                 packageFolder: configRoot,
                                                                 literals: ["module": target.moduleName])
                wires.append("        'r\(index)': IBToolCompiler(configuration: ['config': \(configuration)], "
                           + "document: ['\(resource.bundlePath)': StaticFile(path: '\(fullPath)').output]).files")
            case .localizedFolder, .folder:
                wires.append("        'r\(index)': FolderTreeBuilder(under: '\(resource.bundlePath)', "
                           + "folder: ['folder': Folder(path: '\(fullPath)').manifest]).files")
            case .file:
                copiedFiles.append("            '\(resource.bundlePath)': StaticFile(path: '\(fullPath)').output")
            }
        }
        if !copiedFiles.isEmpty {
            wires.append("        'files': TreeBuilder(input: [\n" + copiedFiles.joined(separator: ",\n") + "\n        ]).files")
        }
        let bundleName = target.resourceBundleName
        let contents   = "\(FormulaIdentifier.bundleContentsFunc(forTarget: target.name))().files"
        return ["func \(FormulaIdentifier.bundleContentsFunc(forTarget: target.name))() =\n" +
                "    TreeMerger(input: [\n" +
                wires.joined(separator: ",\n") + "\n" +
                "    ]).files",
                "func \(FormulaIdentifier.bundleFunc(forTarget: target.name))() =\n" +
                "    TreeMerger(under: '\(bundleName).bundle', input: [\n" +
                "        'contents': \(contents),\n" +
                "        'plist': TreeBuilder(input: ['Info.plist': InfoPlistBuilder(keys: '\(Self.bundleInfoPlistKeys(target: target, packageFolder: pkgRoot, platforms: nil))').plist]).files\n" +
                "    ]).files",
                "func \(FormulaIdentifier.macBundleFunc(forTarget: target.name))() =\n" +
                "    TreeMerger(under: '\(bundleName).bundle/Contents', input: [\n" +
                "        'resources': TreeMerger(under: 'Resources', input: ['contents': \(contents)]).files,\n" +
                "        'plist': TreeBuilder(input: ['Info.plist': InfoPlistBuilder(keys: '\(Self.bundleInfoPlistKeys(target: target, packageFolder: pkgRoot, platforms: ["MacOSX"]))').plist]).files\n" +
                "    ]).files"]
    }

    // MARK: - Test bundles (B-172)

    private func testExecutableFuncName(for targetName: String) -> String {
        "testExecutable\(sanitizedIdentifier(targetName))"
    }

    private func testBundleFuncName(for targetName: String) -> String {
        "testBundle\(sanitizedIdentifier(targetName))"
    }

    /// The funcs making one test target's `.xctest`: the link of every object its code
    /// reaches into a loadable bundle, `testExecutable<Target>()`, with XCTest and the
    /// platform's testing modules; and the bundle as a tree, `testBundle<Target>()`, laid out
    /// as Xcode lays out a Mac one — the executable in `Contents/MacOS`, an `Info.plist` in
    /// `Contents` — with every resource bundle on `bundleWires` at its top, where the
    /// `Bundle.module` accessor of the code in it looks (`Bundle(for:).bundleURL`).
    ///
    /// ISSUE: a binary target's dynamic framework is linked against and not embedded, so a
    /// test bundle reaching one does not load; one app's package, Models, reaches none.
    private func testBundleFuncDefs(testTarget: SPMTarget,
                                    swiftTargets: [SPMTarget],
                                    clangTargets: [SPMTarget],
                                    binaryTargets: [SPMTarget],
                                    testable: Set<String>,
                                    bundleWires: [String],
                                    rootPackageFolder: String,
                                    platform: String?,
                                    lookupAll: (String) -> [SPMTarget],
                                    explicitModules: Bool) -> [String] {
        let executableName = testTarget.name
        var linkerLiterals = ["linkage":             SwiftLinkage.bundle.rawValue,
                              "outputName":          executableName,
                              "findsTestingModules": "true",
                              "arguments":           "-framework,XCTest"]
        if !binaryTargets.isEmpty {
            linkerLiterals[SwiftLinkerConfiguration.frameworksRunpathKey] = "@loader_path"
        }
        let linkerConfig = Self.configurationExpression(namespace: SwiftLinkerConfiguration.settingNamespace,
                                                        packageFolder: buildRoot(defaultingTo: rootPackageFolder),
                                                        literals: linkerLiterals)
        var linkerArgs = "        configuration: ['config': \(linkerConfig)]"
        var objectWires: [String] = []
        for target in clangTargets {
            objectWires += clangObjectEntries(target: target, packageFolder: rootPackageFolder, lookupAll: lookupAll,
                                              explicitModules: explicitModules)
        }
        if !objectWires.isEmpty {
            linkerArgs += ",\n        input: [\n" + objectWires.joined(separator: ",\n") + "\n        ]"
        }
        var systemLibraryWires: [String] = []
        var wiredSystemLibraries = Set<String>()
        for target in swiftTargets {
            for systemLibrary in collectTransitiveSystemLibraries(root: target, lookupAll: lookupAll)
            where wiredSystemLibraries.insert(systemLibrary.name).inserted {
                let folder = systemLibrary.folder(in: systemLibrary.overridePackageFolder ?? rootPackageFolder)
                systemLibraryWires.append("            '\(systemLibrary.name)': Folder(path: '\(folder)').manifest")
            }
        }
        if !systemLibraryWires.isEmpty {
            linkerArgs += ",\n        libraryFolders: [\n" + systemLibraryWires.joined(separator: ",\n") + "\n        ]"
        }
        let requirements = (swiftTargets + clangTargets).reduce(LinkRequirements.none) { union, target in
            union.union(target.linkRequirements(platform: platform))
        }
        if !requirements.isEmpty {
            let literals = requirements.properties.sorted { $0.key < $1.key }
                                                  .map { "\($0.key): '\($0.value)'" }
                                                  .joined(separator: ", ")
            linkerArgs += ",\n        linkRequirements: ['\(testTarget.name)': SettingsLiteral(\(literals)).output]"
        }
        let objectTrees = swiftTargets.map { "'\($0.name)': \(compilerFuncName(for: $0.name, testable: testable))().objects" }
                        + binaryTargets.map { "'\($0.name)': \(sliceFuncName(for: $0.name))().libraries" }
        if !objectTrees.isEmpty {
            linkerArgs += ",\n        objectTrees: [\n" + objectTrees.map { "            " + $0 }.joined(separator: ",\n") + "\n        ]"
        }
        if !binaryTargets.isEmpty {
            linkerArgs += ",\n        frameworkTrees: [\n" + binaryTargets.map {
                "            '\($0.name)': \(sliceFuncName(for: $0.name))().frameworks"
            }.joined(separator: ",\n") + "\n        ]"
        }

        let pkgRoot  = testTarget.overridePackageFolder ?? rootPackageFolder
        let plistKeys: [String: Any] = [
            "CFBundleExecutable":            executableName,
            "CFBundleIdentifier":            Self.targetIdentifier(target: testTarget, packageFolder: pkgRoot),
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName":                  testTarget.name,
            "CFBundlePackageType":           "BNDL",
            "CFBundleSupportedPlatforms":    ["MacOSX"],
        ]
        let plistData = (try? JSONSerialization.data(withJSONObject: plistKeys, options: [.sortedKeys])) ?? Data("{}".utf8)
        let plist = String(decoding: plistData, as: UTF8.self).replacingOccurrences(of: "'", with: "\\u0027")
        let executable = "TreeBuilder(input: ['\(executableName)': \(testExecutableFuncName(for: testTarget.name))().output]).files"
        let infoPlist  = "TreeBuilder(input: ['Info.plist': InfoPlistBuilder(keys: '\(plist)').plist]).files"
        let bundleParts = ["        'executable': TreeMerger(under: 'Contents/MacOS', input: ['files': \(executable)]).files",
                           "        'plist': TreeMerger(under: 'Contents', input: ['files': \(infoPlist)]).files"] + bundleWires
        return ["func \(testExecutableFuncName(for: testTarget.name))() =\n    SwiftLinker(\n" + linkerArgs + "\n    )",
                "func \(testBundleFuncName(for: testTarget.name))() =\n    TreeMerger(input: [\n"
                    + bundleParts.joined(separator: ",\n") + "\n    ]).files"]
    }

    /// The products of one test target: its `.xctest` as a tree, and its run's result, the
    /// line `TestBundleRunner` publishes when every test passed. The run reads the bundle
    /// under its file name and each `testData` folder under its name. With a `walk`, the
    /// classes the walk admits are all the run runs, and the walk's report is a product too.
    private func testProducts(testTarget: SPMTarget, data: [(name: String, folder: String)], rootPackageFolder: String,
                              walk: (list: String?, callGraphs: [String])? = nil) -> [String] {
        let bundleName = "\(testTarget.name).xctest"
        let bundle     = "\(testBundleFuncName(for: testTarget.name))().files"
        let selector   = Self.configSelector(namespace: Self.testBundleRunnerNamespace,
                                            packageFolder: buildRoot(defaultingTo: rootPackageFolder))
        var runnerArgs = "        configuration: ['config': \(selector)],\n" +
                         "        bundle: ['\(bundleName)': \(bundle)]"
        if !data.isEmpty {
            runnerArgs += ",\n        data: [\n" + data.map { entry in
                "            '\(entry.name)': FolderTreeBuilder(folder: ['folder': Folder(path: '\(entry.folder)').manifest]).files"
            }.joined(separator: ",\n") + "\n        ]"
        }
        var blocks = ["product '\(bundleName)/' = \(bundle)"]
        if let walk {
            let walkFunc = "testCallWalk\(sanitizedIdentifier(testTarget.name))"
            let list = walk.list.map { ",\n        list: ['list': StaticFile(path: '\($0)').output]" } ?? ""
            blocks.append("func \(walkFunc)() =\n    \(Self.testCallWalkerNode)(\n" +
                          "        callGraphs: [\n" + walk.callGraphs.joined(separator: ",\n") + "\n        ]" + list + "\n    )")
            blocks.append("product '\(testTarget.name).calls' = \(walkFunc)().report")
            runnerArgs += ",\n        classes: ['classes': \(walkFunc)().admitted]"
        }
        blocks.append("product '\(testTarget.name).result' =\n    \(Self.testBundleRunnerNode)(\n" + runnerArgs + "\n    ).result")
        return blocks
    }

    /// The func compiling every asset catalog of one target in one actool run, as Xcode
    /// compiles a target's catalogs into one `Assets.car`: two runs would each write one,
    /// and the bundle's merge would refuse the pair. A Swift target's run also writes the
    /// Swift Xcode generates for the catalogs' colors and images, `ImageResource.floor1`,
    /// which its compile takes as `GeneratedAssetSymbols.swift` (`buildFuncDef`). The
    /// arguments are Xcode's for a package target (Xcode 26.6, Backyard Birds): the
    /// target's identifier, `backyardbirdsdata.BackyardBirdsData`, which no line of the
    /// text holds — it reads the bundle through `Bundle.module` under `SWIFT_PACKAGE`,
    /// which every package compile defines — and the symbol types alone, no extensions on
    /// SwiftUI's and the platform's own types. A package declaring
    /// `Color.premiumBirdFood` itself over its `ColorResource.premiumBirdFood` compiles
    /// because of the second. Nil for a target with no catalog.
    private func assetCatalogFuncDef(target: SPMTarget, rootPackageFolder: String) -> String? {
        let pkgRoot      = target.overridePackageFolder ?? rootPackageFolder
        let targetFolder = target.folder(in: pkgRoot)
        let catalogs = target.resources.filter { $0.kind == .assetCatalog }.map { resource in
            let fullPath = PackageResources.fullPath(targetFolder: targetFolder, relative: resource.path)
            return "            '\((resource.path as NSString).lastPathComponent)': Folder(path: '\(fullPath)').manifest"
        }
        guard !catalogs.isEmpty else {
            return nil
        }
        var literals: [String: String] = [:]
        if !target.isClangTarget {
            literals = [Self.assetSymbolsLiteral:          "YES",
                        Self.assetSymbolBundleLiteral:     Self.targetIdentifier(target: target, packageFolder: pkgRoot),
                        Self.assetSymbolExtensionsLiteral: "NO"]
        }
        let configuration = Self.configurationExpression(namespace: Self.assetCatalogCompilerNamespace,
                                                         packageFolder: buildRoot(defaultingTo: rootPackageFolder),
                                                         literals: literals)
        return "func \(assetCatalogFuncName(for: target.name))() =\n" +
               "    AssetCatalogCompiler(\n" +
               "        configuration: ['config': \(configuration)],\n" +
               "        catalogs: [\n" + catalogs.joined(separator: ",\n") + "\n        ]\n" +
               "    )"
    }

    /// The identifier Xcode gives a package target: the package's identity — its folder's
    /// name in lower case, as SwiftPM's identity of a remote or local package is — then the
    /// target (`grdb.swift.GRDB`).
    private static func targetIdentifier(target: SPMTarget, packageFolder: String) -> String {
        let identity = (Path(packageFolder).lastComponent ?? packageFolder).lowercased()
        return "\(identity).\(target.name)"
    }

    /// The Info.plist Xcode writes into a package's resource bundle, less the build
    /// machine's and SDK's `DT…` keys: its identifier is the target's, then `resources`
    /// (`grdb.swift.GRDB.resources`), and its development region the package's
    /// `defaultLocalization`, or `en`, Xcode's own. The flat bundle has one as the Mac's
    /// does: without `CFBundleDevelopmentRegion`, a bundle whose development language's
    /// strings live in the source alone and so has no `en.lproj` resolves a lookup through
    /// whichever of its `.lproj` folders `Bundle` prefers, and the iOS app showed Backyard
    /// Birds' backyard names in Hebrew. The flat bundle is platform-blind, so it states no
    /// platform (`platforms` nil); the Mac's states `MacOSX`. A JSON dictionary, sorted,
    /// with no apostrophe to end the formula literal it is written in.
    private static func bundleInfoPlistKeys(target: SPMTarget, packageFolder: String, platforms: [String]?) -> String {
        var keys: [String: Any] = [
            "CFBundleDevelopmentRegion":     target.packageDefaultLocalization ?? "en",
            "CFBundleIdentifier":            targetIdentifier(target: target, packageFolder: packageFolder) + ".resources",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName":                  target.resourceBundleName,
            "CFBundlePackageType":           "BNDL",
        ]
        if let platforms {
            keys["CFBundleSupportedPlatforms"] = platforms
        }
        let data = (try? JSONSerialization.data(withJSONObject: keys, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "\\u0027")
    }

    // Resolves a relative path (which may contain "..") against a base path.
    // Both paths are virtual input-filesystem paths, not real filesystem paths. A path
    // that climbs above the file system comes back empty, which the caller skips as it
    // skips any path outside the input file system.
    private func resolveRelativePath(_ relative: String, from base: String) -> String {
        (Path(base) / Path(relative)).resolvingDotSegments?.string ?? ""
    }
}
