//
//  PrepareTests.swift
//  SemelCLITests
//

import Foundation
import SemelApple
import SemelClang
import SemelMachineFile
import SemelNodeKit
import SemelSwift
@testable import SemelSwiftTool
import XCTest

/// B-59. `semel-swift prepare` derives what a tree of Swift packages needs before Semel can
/// build it. The machine-touching steps — SwiftPM, the network, xcrun — are handed in, so
/// these pin the derivation: which packages are roots, what the files say, and that a
/// file already there is never replaced.
final class PrepareTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-swift-prepare-tests/\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try SemelSwift.register()
        try SemelClang.register()
        try SemelApple.register()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func write(_ relativePath: String, _ content: String = "// swift-tools-version: 5.9\n") throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func folder(_ relativePath: String) -> URL {
        root.appendingPathComponent(relativePath, isDirectory: true).standardizedFileURL
    }

    private func summary(_ name: String, dependsOn: [String] = [], platforms: [String: String] = [:]) -> PackageSummary {
        PackageSummary(name: name, folder: folder(name),
                       pathDependencies: dependsOn.map(folder), platforms: platforms)
    }

    private let swiftc = ToolDescriptor(name: "swiftc", version: "Apple Swift version 6.3.3", platform: "macOS",
                                        architecture: "arm64", recursiveHash: nil)
    private let olderSwiftc = ToolDescriptor(name: "swiftc", version: "Apple Swift version 6.2.0", platform: "macOS",
                                             architecture: "arm64", recursiveHash: nil)
    private let clang = ToolDescriptor(name: "clang", version: "Apple clang version 21.0.0", platform: "macOS",
                                       architecture: "arm64", recursiveHash: nil)
    private let swift = ToolDescriptor(name: "swift", version: "Apple Swift version 6.3.3", platform: "macOS",
                                       architecture: "arm64", recursiveHash: nil)
    private let actool = ToolDescriptor(name: "actool", version: "Apple actool version 26.6 (24765)", platform: "macOS",
                                        architecture: "arm64", recursiveHash: nil)
    private let ibtool = ToolDescriptor(name: "ibtool", version: "Apple ibtool version 26.6 (24765)", platform: "macOS",
                                        architecture: "arm64", recursiveHash: nil)
    private let xcstringstool = ToolDescriptor(name: "xcstringstool", version: "Xcode 26.6 (17F113)", platform: "macOS",
                                               architecture: "arm64", recursiveHash: nil)
    private let xctest = ToolDescriptor(name: "xctest", version: "Xcode 26.6 (17F113)", platform: "macOS",
                                        architecture: "arm64", recursiveHash: nil)
    private let codesign = ToolDescriptor(name: "codesign", version: "Apple codesign version 83.100.6", platform: "macOS",
                                          architecture: "arm64", recursiveHash: nil)

    /// A machine with one SDK of each kind and every tool installed. The namespaces are
    /// the registry's, their machine settings answered from this machine rather than by
    /// xcrun: each key a plugin declares, from the SDK the fake has.
    /// `sdkFingerprint` answers the fingerprint of the SDK by name, as the fake's tree of
    /// it would hash.
    private func facts(descriptors: [ToolDescriptor]? = nil, sdkIdentity: ((String) -> String?)? = nil,
                       sdkFingerprint: ((String) -> String?)? = nil) -> ToolchainFacts {
        let identity: (String) -> String? = sdkIdentity ?? { $0 == "iphonesimulator" ? "26.5 (23F81a)" : "26.5 (25F70)" }
        let fingerprint: (String) -> String? = sdkFingerprint ?? { "fingerprint-of-\($0)" }
        let namespaces = ToolNamespaceRegistry.all.map { entry in
            ToolNamespace(namespace: entry.namespace, toolName: entry.toolName, machineSettingKeys: entry.machineSettingKeys,
                          machineSettings: { platform in
                              var settings: [String: String] = [:]
                              for key in entry.machineSettingKeys.sorted() {
                                  switch key {
                                  case "sdk":        settings[key] = platform.sdkName
                                  case "sdkVersion": settings[key] = identity(platform.sdkName)
                                  case "sdkPath":    settings[key] = "/SDKs/\(platform.sdkName).sdk"
                                  case sdkFingerprintMachineSettingKey: settings[key] = fingerprint(platform.sdkName)
                                  case "codesignAllocatePath": settings[key] = "/Toolchain/usr/bin/codesign_allocate"
                                  case "assetutilPath":        settings[key] = "/usr/bin/assetutil"
                                  default:           settings[key] = "unanswered"
                                  }
                              }
                              return settings
                          })
        }
        return ToolchainFacts(descriptors: descriptors ?? [swiftc, clang, swift, actool, ibtool, xcstringstool, xctest, codesign],
                              namespaces: namespaces, sdkIdentity: identity)
    }

    private func lines(_ text: String) -> [String] {
        text.components(separatedBy: "\n")
    }

    // MARK: - Finding packages

    /// A vendored dependency has a manifest of its own, and so does a checkout under
    /// `.build`; neither is a package of the tree.
    /// A folder holding a Tuist workspace, and no project of its own, is a Tuist root, as a
    /// folder holding a `Project.swift` is; the formula names no configuration, so the one
    /// `Tuist.swift` names is built.
    func test_aTuistWorkspaceIsATuistRootAndItsFormulaLeavesTheConfigurationToTuistSwift() throws {
        try "import ProjectDescription\n".write(to: root.appendingPathComponent("Workspace.swift"), atomically: true, encoding: .utf8)

        guard case .tuistProject = Preparation.RootKind(projectFile: nil, folder: root) else {
            return XCTFail("a Workspace.swift makes a Tuist root")
        }
        let formula = GeneratedFiles.tuistFormula(platform: .iosSimulator)
        XCTAssertTrue(formula.contains("include TuistProjectConverter(path: <.>, root: <.>, sdk: 'iphonesimulator').formula"), formula)
    }

    func test_findsEveryManifestExceptUnderDependenciesAndHiddenFolders() throws {
        try write("Package.swift")
        try write("Packages/Timeline/Package.swift")
        try write("Packages/Models/Package.swift")
        try write("Packages/Dependencies/Nuke/Package.swift")
        try write("Packages/Timeline/.build/checkouts/Nuke/Package.swift")
        try write("Packages/Timeline/Sources/Timeline/Timeline.swift")
        try write("Packages/Timeline/Sources/Timeline/Package.swift", "struct Package {}\n")

        let found = try PackageScan.manifestFolders(under: root)

        XCTAssertEqual(found.map { Preparation.relativePath(of: $0, under: root) },
                       [".", "Packages/Models", "Packages/Timeline"])
    }

    /// A file named `Package.swift` deeper in a package is a source, not a manifest:
    /// purchases-ios keeps its `Package` model at `Sources/Purchasing/Package.swift`, and
    /// running dump-package on that folder failed the whole prepare of the IceCubes app
    /// once the project's vendored packages were summarised (2026-09-28). A manifest opens
    /// with the tools-version line SwiftPM requires.
    /// A vendored checkout is one package: the manifest directly in its folder counts, and
    /// a manifest deeper in it — purchases-ios's `Tests/Package.swift`, which does not parse
    /// on its own — does not.
    func test_aVendoredPackageIsItsRootManifestAlone() throws {
        try write("Dependencies/purchases-ios-spm/Package.swift")
        try write("Dependencies/purchases-ios-spm/Tests/Package.swift")
        try write("Dependencies/purchases-ios-spm/Sources/Purchasing/Package.swift", "public struct Package {}\n")
        try write("Dependencies/Nuke/Package.swift")
        try write("Dependencies/Nuke.semel-lock", "content sha256:00\n")

        let found = try Preparation.vendoredManifestFolders(in: folder("Dependencies"))

        XCTAssertEqual(found.map { Preparation.relativePath(of: $0, under: root) },
                       ["Dependencies/Nuke", "Dependencies/purchases-ios-spm"])
        XCTAssertEqual(try Preparation.vendoredManifestFolders(in: folder("Nowhere")), [])
    }

    func test_aSourceFileNamedPackageSwiftIsNotAManifest() throws {
        try write("Dependencies/purchases-ios-spm/Package.swift")
        try write("Dependencies/purchases-ios-spm/Sources/Purchasing/Package.swift",
                  "import Foundation\n\npublic struct Package: Sendable {}\n")
        try write("Dependencies/Nuke/Package.swift", "// swift-tools-version:5.5\nimport PackageDescription\n")
        try write("Dependencies/Empty/Package.swift", "")

        let found = try PackageScan.manifestFolders(under: folder("Dependencies"))

        XCTAssertEqual(found.map { Preparation.relativePath(of: $0, under: root) },
                       ["Dependencies/Nuke", "Dependencies/purchases-ios-spm"])
    }

    /// dump-package's shape: `dependencies` is a list of one-key objects, `platforms` a
    /// list of name/version pairs. Everything else in it is ignored.
    func test_readsPathDependenciesAndPlatformsFromDumpPackage() throws {
        let json = """
        {"name": "Timeline", "toolsVersion": {"_version": "6.2.0"},
         "dependencies": [
           {"fileSystem": [{"identity": "models", "path": "\(folder("Models").path)"}]},
           {"sourceControl": [{"identity": "nuke", "location": {"remote": [{"urlString": "https://github.com/kean/Nuke.git"}]}}]}
         ],
         "platforms": [{"options": [], "platformName": "ios", "version": "18.0"},
                       {"options": [], "platformName": "visionos", "version": "1.0"}],
         "targets": [], "products": []}
        """
        let summary = try PackageScan.summary(fromDumpPackageJSON: Data(json.utf8), folder: folder("Timeline"))

        XCTAssertEqual(summary.name, "Timeline")
        XCTAssertEqual(summary.pathDependencies, [folder("Models")])
        XCTAssertEqual(summary.platforms, ["ios": "18.0", "visionos": "1.0"])
    }

    /// B-110. The targets the converter compiles, where SwiftPM puts them or where the
    /// manifest says; a test target is not one.
    func test_theSummaryNamesTheCompilableTargetsFolders() throws {
        let json = """
        {"name": "CLib", "dependencies": [], "platforms": [], "products": [],
         "targets": [{"name": "CLib", "type": "regular"},
                     {"name": "Tool", "type": "executable", "path": "Tools/Tool"},
                     {"name": "CLibTests", "type": "test"}]}
        """
        let summary = try PackageScan.summary(fromDumpPackageJSON: Data(json.utf8), folder: folder("CLib"))

        XCTAssertEqual(summary.targets, [PackageSummary.Target(folder: folder("CLib/Sources/CLib")),
                                         PackageSummary.Target(folder: folder("CLib/Tools/Tool"))])
        // But it says the package has tests a formula may ask for (B-172).
        XCTAssertTrue(summary.hasTestTargets)
    }

    /// B-134. A target at its package's root, as PLCrashReporter's is: its folder is the
    /// package folder, and its `sources:` and `exclude:` come with it.
    func test_theSummaryCarriesATargetsSourcesAndExclusions() throws {
        let json = """
        {"name": "PLCrashReporter", "dependencies": [], "platforms": [], "products": [],
         "targets": [{"name": "CrashReporter", "type": "regular", "path": "",
                      "sources": ["Source", "Dependencies/protobuf-c"], "exclude": ["Tools/CrashViewer/"]}]}
        """
        let summary = try PackageScan.summary(fromDumpPackageJSON: Data(json.utf8), folder: folder("plcrashreporter"))

        XCTAssertEqual(summary.targets, [PackageSummary.Target(folder:  folder("plcrashreporter"),
                                                               sources: ["Source", "Dependencies/protobuf-c"],
                                                               exclude: ["Tools/CrashViewer/"])])
    }

    /// B-143. The dot-named files a package's targets declare as resources are what its
    /// lock names: each a file on disk, in no dot-named folder, by its path from the
    /// package, found where SwiftPM finds a target with no `path:` (here under `src`) and
    /// with its dot segments resolved. A dot-named folder, a name the folder lacks and a
    /// plain resource are not named.
    func test_theDotNamedFilesATargetDeclaresAreWhatItsLockNames() throws {
        try write("Kit/src/Kit/Kit.swift", "")
        try write("Kit/src/Kit/Resources/.config.json", "{}")
        try write("Kit/src/Kit/Resources/data.json", "{}")
        try write("Kit/src/.env", "shared")
        try write("Kit/src/Kit/.res/inside.txt", "a folder")
        let json = """
        {"name": "Kit", "dependencies": [], "platforms": [], "products": [],
         "targets": [{"name": "Kit", "type": "regular",
                      "resources": [{"path": "Resources/.config.json", "rule": {"copy": {}}},
                                    {"path": "Resources/data.json", "rule": {"process": {}}},
                                    {"path": "../.env", "rule": {"copy": {}}},
                                    {"path": ".res", "rule": {"copy": {}}},
                                    {"path": ".gone", "rule": {"copy": {}}}]}]}
        """
        let summary = try PackageScan.summary(fromDumpPackageJSON: Data(json.utf8), folder: folder("Kit"))

        XCTAssertEqual(summary.targets.map(\.folder), [folder("Kit/src/Kit")])
        XCTAssertEqual(Preparation.facts(of: summary).hiddenFiles, ["src/.env", "src/Kit/Resources/.config.json"])
    }

    // MARK: - Roots

    /// IceCubes' shape: five packages nothing depends on, reached through which the rest
    /// are built. A package another one names by path publishes nothing of its own, so
    /// the formula must not name it.
    func test_theRootsAreThePackagesNothingDependsOnByPath() {
        let summaries = [
            summary("Timeline", dependsOn: ["Models", "StatusKit"]),
            summary("Explore", dependsOn: ["Models"]),
            summary("StatusKit", dependsOn: ["Models"]),
            summary("Models"),
        ]

        let roots = PackageScan.roots(of: summaries)

        XCTAssertEqual(roots.map(\.name), ["Explore", "Timeline"])
    }

    /// swift-syntax's shape (B-80): the package at the top, and below it the tools and
    /// examples that depend on it by `..` — or on nothing local at all, as `CodeGeneration`
    /// depends on a released swift-syntax by URL. A nested package is never a root, and a
    /// dependency pointing up at its ancestor does not make the ancestor anyone's
    /// dependency: the one root is the package at the top.
    func test_aNestedPackageIsNotARootAndItsDependencyOnItsAncestorDoesNotHideIt() {
        let summaries = [
            summary("swift-syntax"),
            summary("swift-syntax/SwiftParserCLI", dependsOn: ["swift-syntax"]),
            summary("swift-syntax/Examples", dependsOn: ["swift-syntax"]),
            summary("swift-syntax/CodeGeneration"),
        ]

        let roots = PackageScan.roots(of: summaries)

        XCTAssertEqual(roots.map(\.name), ["swift-syntax"])
    }

    /// A dependency is followed through a nested package: a sibling that names a package's
    /// tool reaches the package the tool names above it, so the sibling is the root.
    func test_aPackageReachedThroughAnotherPackagesNestedToolIsNotARoot() {
        let summaries = [
            summary("Lib"),
            summary("Lib/Tool", dependsOn: ["Lib"]),
            summary("App", dependsOn: ["Lib/Tool"]),
        ]

        let roots = PackageScan.roots(of: summaries)

        XCTAssertEqual(roots.map(\.name), ["App"])
    }

    // MARK: - The formula

    func test_theFormulaNamesEachRootThroughOneBuildRoot() {
        let formula = GeneratedFiles.formula(rootPaths: ["Explore", "Timeline"])

        XCTAssertEqual(lines(formula).filter { !$0.hasPrefix("//") }, [
            "func package(p) = SwiftFormulaConverter(path: p, root: <.>).formula",
            "include package(p: <Explore>)",
            "include package(p: <Timeline>)",
            "",
        ])
    }

    // MARK: - The config

    private var everyNamespace: [String] { ToolNamespaceRegistry.all.map(\.namespace) }

    /// B-109. The machine file: every namespace's tool descriptor, and the machine settings
    /// the plugin declares for it — the compiler's SDK by name and identity, clang's by
    /// path where the preprocessor, compiler and linker read it — and nothing of the project's.
    func test_theMachineConfigStatesTheToolsAndTheSDKFactsEachToolDeclares() throws {
        let config = lines(GeneratedFiles.machineConfig(platform: .iosSimulator, facts: facts(), namespaces: everyNamespace))

        XCTAssertTrue(config[0].hasPrefix("// Written by semel-swift prepare for --platform ios-simulator"), "got:\n\(config)")
        for namespace in ["swift.compiler", "swift.linker"] {
            XCTAssertTrue(config.contains("\(namespace).toolDescriptor.name=swiftc"), "got:\n\(config)")
            XCTAssertTrue(config.contains("\(namespace).sdk=iphonesimulator"), "got:\n\(config)")
            XCTAssertTrue(config.contains("\(namespace).sdkVersion=26.5 (23F81a)"), "got:\n\(config)")
        }
        XCTAssertTrue(config.contains("swift.packageReader.toolDescriptor.name=swift"), "got:\n\(config)")
        XCTAssertFalse(config.contains { $0.hasPrefix("swift.packageReader.sdk") }, "the reader declares no SDK")
        // The compiler too: with modules it loads, from the SDK, the modules its
        // preprocessed Objective-C still imports (B-77).
        for namespace in ["clang.linker", "clang.preprocessor", "clang.compiler"] {
            XCTAssertTrue(config.contains("\(namespace).toolDescriptor.name=clang"), "got:\n\(config)")
            XCTAssertTrue(config.contains("\(namespace).sdkPath=/SDKs/iphonesimulator.sdk"), "got:\n\(config)")
        }
        XCTAssertFalse(config.contains { $0.hasPrefix("clang.archiver.sdkPath") }, "the archiver reads no SDK")
        XCTAssertTrue(config.contains("apple.assetCatalogCompiler.toolDescriptor.name=actool"), "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.stringCatalogCompiler.toolDescriptor.name=xcstringstool"), "got:\n\(config)")
        XCTAssertFalse(config.contains { !$0.hasPrefix(HostBuild.namespacePrefix) && ($0.contains(".target=") || $0.contains("Standard=")) },
                       "the project's choices are not the machine's, got:\n\(config)")
        // A build for the Mac is told the Mac's triple whatever the platform: a fact of the
        // machine, which its block holds.
        XCTAssertTrue(config.contains { $0.hasPrefix("\(HostBuild.swiftNamespace).target=") }, "got:\n\(config)")
    }

    /// B-109. The project file: the target per tool at the deployment version, actool's
    /// platform facts, and the C standards under a comment naming them the choice they
    /// are — and no tool descriptor, which is the machine's.
    func test_theProjectConfigStatesTheTargetAndTheChoicesEachToolNeeds() throws {
        let config = lines(GeneratedFiles.projectConfig(platform: .iosSimulator, deploymentVersion: "18.0",
                                                        facts: facts(), namespaces: everyNamespace))

        XCTAssertTrue(config[0].hasPrefix("// Written by semel-swift prepare for --platform ios-simulator"), "got:\n\(config)")
        for namespace in ["swift.compiler", "swift.linker", "clang.compiler", "clang.linker", "clang.preprocessor"] {
            XCTAssertTrue(config.contains("\(namespace).target=arm64-apple-ios18.0-simulator"), "got:\n\(config)")
        }
        for namespace in ["clang.compiler", "clang.linker", "clang.preprocessor"] {
            let standard = try XCTUnwrap(config.firstIndex(of: "\(namespace).cStandard=gnu11"), "got:\n\(config)")
            XCTAssertTrue(config[standard - 1].hasPrefix("// prepare's starting point, not clang's default"), "got:\n\(config)")
            XCTAssertTrue(config.contains("\(namespace).cxxStandard=c++17"), "got:\n\(config)")
        }
        // Explicit clang modules, the default, stated for the two nodes that read the
        // setting (#276), and for no other.
        for namespace in ["clang.preprocessor", "swift.compiler"] {
            let explicit = try XCTUnwrap(config.firstIndex(of: "\(namespace).explicitModules=true"), "got:\n\(config)")
            XCTAssertTrue(config[explicit - 1].hasPrefix("// the default: each clang module built once"), "got:\n\(config)")
        }
        XCTAssertEqual(config.filter { $0.contains(".explicitModules=") }.count, 2, "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.assetCatalogCompiler.platform=iphonesimulator"), "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.assetCatalogCompiler.minimumDeploymentTarget=18.0"), "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.assetCatalogCompiler.targetDevices=iphone,ipad"), "got:\n\(config)")
        XCTAssertFalse(config.contains { $0.hasPrefix("apple.stringCatalogCompiler") || $0.hasPrefix("swift.packageReader") },
                       "a tool with nothing of the project's to say has no block, got:\n\(config)")
        XCTAssertFalse(config.contains { $0.contains("toolDescriptor") || $0.contains("sdk") },
                       "the machine's facts are not the project's, got:\n\(config)")
    }

    /// B-68. A block nothing reads is reported as unused keys on every build, so the
    /// config carries the namespaces the formula's converters select from and no other:
    /// a tree of packages never links through clang and compiles no catalogs; a project
    /// compiles catalogs, and with no C target in its packages reads no clang settings.
    func test_theConfigCarriesOnlyTheNamespacesTheFormulaReads() throws {
        try write("Packages/Timeline/Package.swift")
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)

        try Preparation.run(folder: folder("Packages"), platform: .iosSimulator, steps: steps())
        try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        let packages = try String(contentsOf: folder("Packages").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        for namespace in ["swift.packageReader", "swift.compiler", "swift.linker"] {
            XCTAssertTrue(packages.contains("\(namespace).toolDescriptor.name="), "got:\n\(packages)")
        }
        XCTAssertFalse(packages.contains("clang."), "a tree with no C target reads no clang settings (B-110), got:\n\(packages)")
        XCTAssertFalse(packages.contains("apple."), "got:\n\(packages)")

        let project = try String(contentsOf: folder("App").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        for namespace in ["swift.packageReader", "swift.compiler", "swift.linker",
                          "apple.assetCatalogCompiler", "apple.stringCatalogCompiler"] {
            XCTAssertTrue(project.contains("\(namespace).toolDescriptor.name="), "got:\n\(project)")
        }
        XCTAssertFalse(project.contains("clang."), "a project with no C target in its packages reads no clang settings, got:\n\(project)")
    }

    /// B-77. A project's local packages are found where its converter finds them — here a
    /// package directly in a synchronized folder no target owns, NetNewsWire's form — and
    /// their languages decide the config: a C target in one brings the clang blocks.
    func test_aProjectsPackagesInASynchronizedFolderAreFoundAndDecideTheLanguages() throws {
        try write("App/App.xcodeproj/project.pbxproj", synchronizedModulesFixture)
        try write("App/Modules/CLib/Package.swift")
        try write("App/Modules/CLib/Sources/CLib/lib.c", "int lib(void) { return 1; }\n")
        try write("App/Modules/Notes/README.md", "Not a package.\n")

        let report = try Preparation.run(folder: folder("App"), platform: .macos, steps: steps())

        XCTAssertEqual(report.localPackages, [folder("App/Modules/CLib")])
        let machine = try String(contentsOf: folder("App").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        for namespace in ["swift.compiler", "clang.preprocessor", "clang.compiler", "apple.assetCatalogCompiler"] {
            XCTAssertTrue(machine.contains("\(namespace).toolDescriptor.name="), "got:\n\(machine)")
        }
        XCTAssertFalse(machine.contains("clang.linker"), "got:\n\(machine)")
    }

    /// B-172. A root package with a test target may have its tests asked for, and a formula
    /// that asks reads the test bundle runner's settings and the string catalog compiler's,
    /// which build and run the bundle; a tree without one reads neither.
    func test_theConfigCarriesTheTestNamespacesWhenARootHasTestTargets() throws {
        try write("WithTests/Kit/Package.swift")
        try write("WithoutTests/Kit/Package.swift")

        try Preparation.run(folder: folder("WithTests"), platform: .macos, steps: steps(withTestTargets: ["Kit"]))
        try Preparation.run(folder: folder("WithoutTests"), platform: .macos, steps: steps())

        let withTests = try String(contentsOf: folder("WithTests").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertTrue(withTests.contains("apple.testBundleRunner.toolDescriptor.name=xctest"), "got:\n\(withTests)")
        XCTAssertTrue(withTests.contains("apple.stringCatalogCompiler.toolDescriptor.name=xcstringstool"), "got:\n\(withTests)")
        let withoutTests = try String(contentsOf: folder("WithoutTests").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertFalse(withoutTests.contains("apple."), "got:\n\(withoutTests)")
    }

    /// B-110. A target folder holding C sources and no Swift is compiled through clang, so
    /// that tree's config carries the clang blocks; the converter's own rule decides.
    func test_theConfigCarriesTheClangNamespacesWhenATargetIsCFamily() throws {
        try write("Packages/CLib/Package.swift")
        try write("Packages/CLib/Sources/CLib/lib.c", "int lib(void) { return 1; }\n")
        try write("Packages/CLib/Sources/CLib/include/lib.h", "int lib(void);\n")

        try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())

        let config = try String(contentsOf: folder("Packages").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        for namespace in ["swift.compiler", "clang.preprocessor", "clang.compiler"] {
            XCTAssertTrue(config.contains("\(namespace).toolDescriptor.name="), "got:\n\(config)")
        }
        XCTAssertFalse(config.contains("clang.linker"), "got:\n\(config)")
    }

    /// B-159. A package target with an asset catalog compiles it in one actool run, whose
    /// symbols its compile reads, so a tree of library packages — IceCubes' DesignSystem
    /// holds `Resources/Colors.xcassets` — runs actool and its config carries both halves
    /// of actool's block, for every platform: the tool and `assetutil` in the machine's,
    /// the platform, the deployment version and the devices in the project's.
    func test_theConfigCarriesTheAssetCatalogCompilerWhenATargetHasACatalog() throws {
        for platform in Platform.allCases {
            let tree = "\(platform.rawValue)/Packages"
            try write("\(tree)/DesignSystem/Package.swift")
            try write("\(tree)/DesignSystem/Sources/DesignSystem/Theme.swift", "struct Theme {}\n")
            try write("\(tree)/DesignSystem/Sources/DesignSystem/Resources/Colors.xcassets/Contents.json", "{}\n")

            try Preparation.run(folder: folder(tree), platform: platform, steps: steps())

            let machine = try String(contentsOf: folder(tree).appendingPathComponent("semel.machine.config"), encoding: .utf8)
            XCTAssertTrue(machine.contains("apple.assetCatalogCompiler.toolDescriptor.name=actool"), "\(platform): got:\n\(machine)")
            XCTAssertTrue(machine.contains("apple.assetCatalogCompiler.assetutilPath=/usr/bin/assetutil"), "\(platform): got:\n\(machine)")
            XCTAssertFalse(machine.contains("apple.stringCatalogCompiler"), "\(platform): got:\n\(machine)")
            let project = lines(try String(contentsOf: folder(tree).appendingPathComponent("semel.config"), encoding: .utf8))
            XCTAssertTrue(project.contains("apple.assetCatalogCompiler.platform=\(platform.sdkName)"), "\(platform): got:\n\(project)")
            XCTAssertTrue(project.contains("apple.assetCatalogCompiler.minimumDeploymentTarget=26.5"), "\(platform): got:\n\(project)")
            XCTAssertTrue(project.contains("apple.assetCatalogCompiler.targetDevices=\(platform.targetDevices)"),
                          "\(platform): got:\n\(project)")
        }
    }

    /// A catalog the converter's walk never reaches — in a hidden folder, or inside a
    /// documentation catalog — is compiled by nothing, and brings no block.
    func test_aCatalogTheConvertersWalkDoesNotReachBringsNoAssetCatalogCompiler() throws {
        try write("Packages/Lib/Package.swift")
        try write("Packages/Lib/Sources/Lib/Lib.swift", "struct Lib {}\n")
        try write("Packages/Lib/Sources/Lib/.old/Colors.xcassets/Contents.json", "{}\n")
        try write("Packages/Lib/Sources/Lib/Lib.docc/Resources/Images.xcassets/Contents.json", "{}\n")

        try Preparation.run(folder: folder("Packages"), platform: .iosSimulator, steps: steps())

        let machine = try String(contentsOf: folder("Packages").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertFalse(machine.contains("apple."), "got:\n\(machine)")
    }

    /// The converter's rule, as `prepare` asks it of the folders it reads from the disk.
    func test_whetherATargetCompilesACatalogFollowsTheConvertersWalk() {
        let paths = ["Lib.swift", "Resources", "Resources/Colors.xcassets"]

        XCTAssertTrue(SemelSwift.compilesAssetCatalog(inTargetFolderHolding: paths))
        XCTAssertFalse(SemelSwift.compilesAssetCatalog(inTargetFolderHolding: paths, exclude: ["Resources"]),
                       "an excluded folder is not walked")
        XCTAssertFalse(SemelSwift.compilesAssetCatalog(inTargetFolderHolding: paths, sources: ["Lib.swift"]),
                       "outside the sources and declaring nothing, the catalog is not found by type")
        XCTAssertTrue(SemelSwift.compilesAssetCatalog(inTargetFolderHolding: paths, sources: ["Lib.swift"], resources: ["Resources"]),
                      "a declared folder is walked whatever the sources")
        XCTAssertTrue(SemelSwift.compilesAssetCatalog(inTargetFolderHolding: [], resources: ["../Shared/Media.xcassets"]),
                      "a declared catalog is one wherever it is")
        XCTAssertFalse(SemelSwift.compilesAssetCatalog(inTargetFolderHolding: ["Data.bundle", "Data.bundle/Colors.xcassets"]),
                       "a folder that is a resource whole is not entered")
    }

    /// B-109. A machine file `semel-clang` wrote there — for a formula that includes both
    /// preludes — keeps its part: prepare rewrites its own, takes out of the other part the
    /// namespaces it writes itself (the clang compiler and preprocessor, for a C target),
    /// and leaves the rest. A second run finds the file as the first left it.
    func test_theMachineFileKeepsWhatSemelClangWroteThere() throws {
        try write("Packages/CLib/Package.swift")
        try write("Packages/CLib/Sources/CLib/lib.c", "int lib(void) { return 1; }\n")
        let machineFile = folder("Packages").appendingPathComponent("semel.machine.config")
        let clangPart = ToolNamespaceRegistry.all.filter { ["clang.compiler", "clang.linker"].contains($0.namespace) }
        try MachineFile.text(writtenBy: "semel-clang", platform: .macos, descriptors: [clang], namespaces: clangPart)
            .write(to: machineFile, atomically: true, encoding: .utf8)

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())

        XCTAssertEqual(report.machineFileKept, [MachineFile.Kept(writer: "semel-clang", namespaces: ["clang.linker"])])
        let text = try String(contentsOf: machineFile, encoding: .utf8)
        let sections = MachineFile.sections(in: text)
        XCTAssertEqual(sections.map(\.writer), ["semel-clang", "semel-swift prepare"], text)
        XCTAssertEqual(sections.map(\.namespaces), [["clang.linker"],
                                                     ["clang.compiler", "clang.preprocessor", "swift.compiler",
                                                      "swift.linker", "swift.packageReader"]], text)

        try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())
        XCTAssertEqual(try String(contentsOf: machineFile, encoding: .utf8), text)
    }

    // MARK: - The SDK as a machine fact (B-47)

    /// Every namespace whose tool reads the SDK carries the fingerprint of its tree beside
    /// the name or path, so a changed SDK is a changed line in a pushed file; the reader
    /// and the archiver read no SDK and carry none.
    func test_theMachineFileCarriesTheSDKFingerprintWhereAToolReadsTheSDK() throws {
        let config = lines(GeneratedFiles.machineConfig(platform: .iosSimulator, facts: facts(), namespaces: everyNamespace))

        for namespace in ["swift.compiler", "swift.linker", "clang.preprocessor", "clang.compiler", "clang.linker",
                          "apple.ibToolCompiler"] {
            XCTAssertTrue(config.contains("\(namespace).sdkFingerprint=fingerprint-of-iphonesimulator"), "got:\n\(config)")
        }
        for namespace in ["swift.packageReader", "clang.archiver", "apple.assetCatalogCompiler"] {
            XCTAssertFalse(config.contains { $0.hasPrefix("\(namespace).sdkFingerprint") }, "got:\n\(config)")
        }
    }

    /// An Xcode update that keeps the SDK's version and build, or an SDK edited in place,
    /// changes the fingerprint and nothing else; the next prepare rewrites the line, and
    /// the file it leaves differs from the one before only there.
    func test_aSecondPrepareAfterTheSDKChangesRewritesTheFingerprint() throws {
        try write("Packages/CLib/Package.swift")
        try write("Packages/CLib/Sources/CLib/lib.c", "int lib(void) { return 1; }\n")
        let machineFile = folder("Packages").appendingPathComponent("semel.machine.config")

        try Preparation.run(folder: folder("Packages"), platform: .macos,
                            steps: steps(facts: facts(sdkFingerprint: { _ in "before-the-update" })))
        let before = try String(contentsOf: machineFile, encoding: .utf8)
        try Preparation.run(folder: folder("Packages"), platform: .macos,
                            steps: steps(facts: facts(sdkFingerprint: { _ in "after-the-update" })))
        let after = try String(contentsOf: machineFile, encoding: .utf8)

        XCTAssertTrue(before.contains("swift.compiler.sdkFingerprint=before-the-update"), before)
        XCTAssertTrue(after.contains("swift.compiler.sdkFingerprint=after-the-update"), after)
        XCTAssertTrue(after.contains("clang.compiler.sdkFingerprint=after-the-update"), after)
        XCTAssertFalse(after.contains("before-the-update"), after)
        XCTAssertEqual(before.replacingOccurrences(of: "before-the-update", with: "after-the-update"), after,
                       "only the fingerprint moved")
    }

    /// B-55. The whole tree decides, as it does for the converter: a C target whose
    /// sources all sit in subfolders is still one, and a `.swift` in a subfolder makes a
    /// Swift target of a folder with a C source at its top.
    func test_aTargetFoldersNestedFilesDecideItsLanguage() throws {
        try write("Packages/CLib/Package.swift")
        try write("Packages/CLib/Sources/CLib/core/lib.c", "int lib(void) { return 1; }\n")
        try write("Packages/CLib/Sources/CLib/include/lib.h", "int lib(void);\n")
        try write("Packages/Mixed/Package.swift")
        try write("Packages/Mixed/Sources/Mixed/shim.c", "int shim(void) { return 1; }\n")
        try write("Packages/Mixed/Sources/Mixed/Views/Main.swift", "import Foundation\n")

        let summaries = [
            PackageSummary(name: "CLib", folder: folder("Packages/CLib"), pathDependencies: [], platforms: [:],
                           targets: [.init(folder: folder("Packages/CLib/Sources/CLib"))]),
            PackageSummary(name: "Mixed", folder: folder("Packages/Mixed"), pathDependencies: [], platforms: [:],
                           targets: [.init(folder: folder("Packages/Mixed/Sources/Mixed"))]),
        ]
        XCTAssertTrue(GeneratedFiles.hasCFamilyTargets(in: [summaries[0]]))
        XCTAssertFalse(GeneratedFiles.hasCFamilyTargets(in: [summaries[1]]))
    }

    /// B-134. A target at its package's root holds the package's own `Package.swift` and
    /// its tests' Swift; only what `sources:` names, less `exclude:`, decides its language,
    /// as it does for the converter.
    func test_aTargetsSourcesAndExclusionsBoundWhatDecidesItsLanguage() throws {
        try write("Dependencies/plcrashreporter/Package.swift")
        try write("Dependencies/plcrashreporter/Source/PLCrashReporter.m", "int reporter;\n")
        try write("Dependencies/plcrashreporter/Source/Skipped/Shim.swift", "import Foundation\n")
        try write("Dependencies/plcrashreporter/Tests/ReporterTests.swift", "import XCTest\n")
        let root = folder("Dependencies/plcrashreporter")

        func package(sources: [String], exclude: [String]) -> PackageSummary {
            PackageSummary(name: "PLCrashReporter", folder: root, pathDependencies: [], platforms: [:],
                           targets: [.init(folder: root, sources: sources, exclude: exclude)])
        }
        XCTAssertTrue(GeneratedFiles.hasCFamilyTargets(in: [package(sources: ["Source"], exclude: ["Source/Skipped/"])]))
        XCTAssertFalse(GeneratedFiles.hasCFamilyTargets(in: [package(sources: ["Source"], exclude: [])]),
                       "a Swift file in scope makes it Swift")
        XCTAssertFalse(GeneratedFiles.hasCFamilyTargets(in: [package(sources: [], exclude: [])]),
                       "the whole folder holds the manifest and the tests")
    }

    /// B-77. A package target holding a xib compiles it with ibtool into its bundle, so a
    /// project reaching the package reads ibtool's settings whether or not its own targets
    /// hold one; an excluded xib is nothing.
    func test_aPackageTargetsXibIsSeenForIBTool() throws {
        try write("Modules/RSCore/Package.swift")
        try write("Modules/RSCore/Sources/RSCoreResources/Resources.swift", "import Foundation\n")
        try write("Modules/RSCore/Sources/RSCoreResources/Windows/WebViewWindow.xib", "<document/>\n")
        let target = folder("Modules/RSCore/Sources/RSCoreResources")

        func package(exclude: [String]) -> PackageSummary {
            PackageSummary(name: "RSCore", folder: folder("Modules/RSCore"), pathDependencies: [], platforms: [:],
                           targets: [.init(folder: target, exclude: exclude)])
        }
        XCTAssertTrue(GeneratedFiles.hasInterfaceBuilderDocuments(in: [package(exclude: [])]))
        XCTAssertFalse(GeneratedFiles.hasInterfaceBuilderDocuments(in: [package(exclude: ["Windows/"])]))
    }

    /// B-122. The tree's languages are decided after vendoring: a Swift root whose git
    /// dependency brings a C target — swift-cmark under IceCubes — reads the clang
    /// settings like a tree with a C target of its own, and a scan taken before the copy
    /// could not see it. The nightly's fresh clone failed on exactly this.
    func test_theConfigCarriesTheClangNamespacesWhenAVendoredDependencyIsCFamily() throws {
        try write("Packages/App/Package.swift")
        try write("Packages/App/Sources/App/App.swift", "import Foundation\n")
        let vendoring: ([URL], URL) throws -> [Vendoring.Copied] = { _, into in
            let cmark = into.appendingPathComponent("cmark", isDirectory: true)
            try self.write(Preparation.relativePath(of: cmark.appendingPathComponent("Package.swift"), under: self.root))
            try self.write(Preparation.relativePath(of: cmark.appendingPathComponent("Sources/cmark/cmark.c"), under: self.root),
                           "int cmark(void) { return 1; }\n")
            return []
        }

        try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps(vendored: vendoring))

        let machine = try String(contentsOf: folder("Packages").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        let project = try String(contentsOf: folder("Packages").appendingPathComponent("semel.config"), encoding: .utf8)
        for namespace in ["swift.compiler", "clang.preprocessor", "clang.compiler"] {
            XCTAssertTrue(machine.contains("\(namespace).toolDescriptor.name="), "got:\n\(machine)")
        }
        XCTAssertTrue(project.contains("clang.compiler.target="), "the project half carries clang's target too, got:\n\(project)")
    }

    /// A namespace a converter reads that no toolchain declares would be silently left
    /// out of the config, and the build would then fail naming the missing key.
    func test_everyNamespaceAConverterReadsIsDeclaredByAToolchain() {
        let declared = Set(everyNamespace)

        for namespace in GeneratedFiles.packageTreeNamespaces(forCFamilyTargets: true, compilingAssetCatalogs: true)
                         + GeneratedFiles.projectNamespaces(forCFamilyTargets: true,
                                                            compiledSources: .init(hasCFamilySources: true,
                                                                                   hasInterfaceBuilderDocuments: true),
                                                            platform: .macos) {
            XCTAssertTrue(declared.contains(namespace), "\(namespace) is read but not declared; declared: \(declared.sorted())")
        }
    }

    /// A formula already there is kept, and it may select namespaces the converter's
    /// formula would not — a hand-written app formula compiles catalogs. The config
    /// carries what the kept formula selects too, read from its `prefix: '…'` literals.
    func test_theConfigCarriesTheNamespacesAKeptFormulaSelects() throws {
        try write("App/HelloKit/Package.swift")
        try write("App/semel.fmla", """
            func settings(prefix) = ConfigFilter(prefix: prefix, input: ['config': StaticFile(path: <semel.config>).output]).output
            include SwiftFormulaConverter(path: <HelloKit>, root: <.>).formula
            func assets() = AssetCatalogCompiler(configuration: ['config': settings(prefix: 'apple.assetCatalogCompiler')])
            func strings() = StringCatalogCompiler(configuration: ['config': settings(prefix: 'apple.stringCatalogCompiler')])
            """)

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(report.kept.map(\.lastPathComponent), ["semel.fmla"])
        let config = try String(contentsOf: folder("App").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertTrue(config.contains("apple.assetCatalogCompiler.toolDescriptor.name=actool"), "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.stringCatalogCompiler.toolDescriptor.name=xcstringstool"), "got:\n\(config)")
        XCTAssertTrue(config.contains("swift.compiler.toolDescriptor.name=swiftc"), "the package set is still there, got:\n\(config)")
    }

    func test_namespacesSelectedInFormulaTextAreTheDistinctPrefixLiterals() {
        let formula = "a(prefix: 'swift.compiler') b(prefix: 'clang.linker') c(prefix: 'swift.compiler') ConfigFilter(prefix: prefix, x)"

        XCTAssertEqual(MachineFile.namespaces(selectedIn: formula), ["clang.linker", "swift.compiler"])
    }

    /// B-108. A formula that includes a prelude names no prefix itself; the prelude funcs
    /// it calls do, and the funcs those call. A prelude included and never called selects
    /// nothing.
    func test_aFormulaSelectsWhatThePreludeFuncsItCallsSelect() throws {
        try SemelSwift.register()
        try SemelApple.register()
        let formula = "include 'swift'\ninclude 'apple'\nproduct 'x' = swift.executable(sources: <S>, name: 'X', settings: <c>)"

        XCTAssertEqual(MachineFile.namespaces(selectedIn: formula), ["swift.compiler", "swift.linker"])
    }

    /// The HelloApp fixture's calls: `apple.infoPlist` reaches the asset catalog compiler
    /// through `assets`, and `apple.resources` the string catalog compiler as well.
    func test_aPreludeFuncReachesTheFuncsItCalls() throws {
        try SemelApple.register()
        let formula = "include 'apple'\nproduct 'x' = apple.infoPlist(base: <I>, catalog: <A>, appIcon: 'I', settings: <c>)"
        let both    = formula + "\nproduct 'y/' = apple.resources(catalog: <A>, appIcon: 'I', strings: <R>, settings: <c>)"

        XCTAssertEqual(MachineFile.namespaces(selectedIn: formula), ["apple.assetCatalogCompiler"])
        XCTAssertEqual(MachineFile.namespaces(selectedIn: both), ["apple.assetCatalogCompiler", "apple.stringCatalogCompiler"])
    }

    func test_theConfigForMacOSNamesTheMacOSSDK() throws {
        let machine = lines(GeneratedFiles.machineConfig(platform: .macos, facts: facts(), namespaces: everyNamespace))
        let project = lines(GeneratedFiles.projectConfig(platform: .macos, deploymentVersion: "14.0",
                                                         facts: facts(), namespaces: everyNamespace))

        XCTAssertTrue(machine.contains("swift.compiler.sdk=macosx"), "got:\n\(machine)")
        XCTAssertTrue(machine.contains("swift.compiler.sdkVersion=26.5 (25F70)"), "got:\n\(machine)")
        XCTAssertTrue(project.contains("swift.compiler.target=arm64-apple-macosx14.0"), "got:\n\(project)")
    }

    /// A config names one version; of several installed, the newest.
    func test_aToolInstalledTwiceIsPinnedToTheNewest() throws {
        let config = lines(GeneratedFiles.machineConfig(platform: .macos,
                                                        facts: facts(descriptors: [olderSwiftc, swiftc, clang, swift]),
                                                        namespaces: everyNamespace))

        XCTAssertTrue(config.contains("swift.compiler.toolDescriptor.version=Apple Swift version 6.3.3"), "got:\n\(config)")
        XCTAssertFalse(config.contains("swift.compiler.toolDescriptor.version=Apple Swift version 6.2.0"))
    }

    func test_aMissingToolLeavesACommentNotASetting() throws {
        let config = lines(GeneratedFiles.machineConfig(platform: .macos, facts: facts(descriptors: [swiftc, swift]),
                                                        namespaces: everyNamespace))

        XCTAssertTrue(config.contains("// clang.compiler: no clang is installed on this machine"), "got:\n\(config)")
        XCTAssertFalse(config.contains { $0.hasPrefix("clang.compiler.toolDescriptor") })
    }

    /// Whatever the manifests declare: a machine without the platform's SDK cannot build
    /// for it, and prepare says so once rather than leaving every tool to.
    func test_aMissingSDKIsAnError() throws {
        try write("Packages/Timeline/Package.swift")

        XCTAssertThrowsError(try Preparation.run(folder: folder("Packages"), platform: .iosSimulator,
                                                 steps: steps(facts: facts(sdkIdentity: { _ in nil })))) { error in
            XCTAssertTrue("\(error)".contains("no iphonesimulator SDK"), "\(error)")
        }
    }

    // MARK: - Deployment version

    /// A root declaring 18.0 cannot be built for 17.0 whatever its dependencies allow.
    func test_theDeploymentVersionIsTheHighestAnyPackageDeclares() {
        let summaries = [summary("A", platforms: ["ios": "17.0"]),
                         summary("B", platforms: ["ios": "18.0", "macos": "14.0"]),
                         summary("C")]

        XCTAssertEqual(GeneratedFiles.deploymentVersion(for: .iosSimulator, in: summaries), "18.0")
        XCTAssertEqual(GeneratedFiles.deploymentVersion(for: .macos, in: summaries), "14.0")
        XCTAssertNil(GeneratedFiles.deploymentVersion(for: .macos, in: [summary("C")]))
    }

    func test_theSDKVersionIsItsIdentityWithoutTheBuild() {
        XCTAssertEqual(GeneratedFiles.version(fromSDKIdentity: "26.5 (23F81a)"), "26.5")
    }

    // MARK: - Running it

    /// `vendored` stands in for resolving and copying both; `vendoredChecking`, when given,
    /// is handed the manifest reader too, for a fake that runs the real copy step over
    /// checkouts it laid out itself.
    private func steps(vendored: @escaping ([URL], URL) throws -> [Vendoring.Copied] = { _, _ in [] },
                       vendoredChecking: (([URL], URL, Vendoring.ReadManifestFacts) throws -> [Vendoring.Copied])? = nil,
                       facts: ToolchainFacts? = nil,
                       binaryTargets: [String: [PackageSummary.BinaryTarget]] = [:],
                       withTestTargets: Set<String> = []) -> Preparation.Steps {
        let vendor = vendoredChecking ?? { roots, into, _ in try vendored(roots, into) }
        return Preparation.Steps(
            summarize: { folder in
                let name = folder.lastPathComponent
                let dependsOn = name == "Timeline" ? [self.folder("Packages/Models")] : []
                // One target per package, at SwiftPM's default place, as the live scan
                // would read it from the manifest.
                return PackageSummary(name: name, folder: folder, pathDependencies: dependsOn,
                                      platforms: name == "Timeline" ? ["ios": "18.0"] : [:],
                                      targets: [.init(folder: folder.appendingPathComponent("Sources/\(name)", isDirectory: true))],
                                      binaryTargets: binaryTargets[name] ?? [],
                                      hasTestTargets: withTestTargets.contains(name))
            },
            vendor: vendor,
            vendorProject: { project, into, _ in
                self.vendoredProject = (project, into)
                return []
            },
            facts: { facts ?? self.facts() })
    }

    private var vendoredProject: (URL, URL)?

    /// A project file in the OpenStep form Xcode writes, cut to what `prepare` reads: one
    /// application with a deployment target, and a project-level xcconfig.
    private let projectFixture = """
        // !$*UTF8*$!
        {
            objects = {
                P1 = { isa = PBXProject; buildConfigurationList = CL1; mainGroup = G1; targets = ( T1 ); };
                CL1 = { isa = XCConfigurationList; buildConfigurations = ( C1 ); };
                C1 = { isa = XCBuildConfiguration; name = Debug; baseConfigurationReference = XC1; buildSettings = { }; };
                XC1 = { isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = App.xcconfig; sourceTree = "<group>"; };
                G1 = { isa = PBXGroup; children = ( ); sourceTree = "<group>"; };
                T1 = { isa = PBXNativeTarget; name = App; productType = "com.apple.product-type.application";
                       buildConfigurationList = CL2; buildPhases = ( ); fileSystemSynchronizedGroups = ( ); packageProductDependencies = ( ); };
                CL2 = { isa = XCConfigurationList; buildConfigurations = ( C2 ); };
                C2 = { isa = XCBuildConfiguration; name = Debug; buildSettings = { IPHONEOS_DEPLOYMENT_TARGET = 18.5; PRODUCT_NAME = App;
                       PRODUCT_BUNDLE_IDENTIFIER = "$(BUNDLE_ID_PREFIX).App"; }; };
            };
            rootObject = P1;
        }
        """

    /// The fixture above with a synchronized `Modules` folder that no target owns, where
    /// Xcode finds the packages the project file does not name.
    private var synchronizedModulesFixture: String {
        projectFixture
            .replacingOccurrences(of: "G1 = { isa = PBXGroup; children = ( ); sourceTree = \"<group>\"; };",
                                  with: "G1 = { isa = PBXGroup; children = ( SG1 ); sourceTree = \"<group>\"; };\n"
                                      + "SG1 = { isa = PBXFileSystemSynchronizedRootGroup; path = Modules; sourceTree = \"<group>\"; };")
    }

    func test_writesTheFormulaAndConfigBesideThePackagesAndVendorsTheRoots() throws {
        try write("Packages/Timeline/Package.swift")
        try write("Packages/Models/Package.swift")
        var vendoredRoots: [URL] = []
        var vendoredInto: URL?

        let report = try Preparation.run(folder: folder("Packages"), platform: .iosSimulator,
                                            steps: steps(vendored: { roots, into in
                                                vendoredRoots = roots
                                                vendoredInto = into
                                                return []
                                            }))

        XCTAssertEqual(report.roots.map(\.name), ["Timeline"])
        XCTAssertEqual(vendoredRoots, [folder("Packages/Timeline")])
        XCTAssertEqual(vendoredInto, folder("Packages/Dependencies"))
        XCTAssertEqual(report.written.map(\.lastPathComponent), ["semel.fmla", "semel.config", "semel.machine.config"])
        let formula = try String(contentsOf: folder("Packages").appendingPathComponent("semel.fmla"), encoding: .utf8)
        XCTAssertTrue(formula.contains("include package(p: <Timeline>)"), "got:\n\(formula)")
        let config = try String(contentsOf: folder("Packages").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(config.contains("swift.compiler.target=arm64-apple-ios18.0-simulator"), "got:\n\(config)")
    }

    // MARK: - A folder holding a project

    /// An `.xcodeproj` makes the folder a project: it is the one root, its packages are
    /// resolved through Xcode, the formula names the converter, and the config's target
    /// carries the application's deployment target.
    func test_aProjectIsTheRootAndItsDeploymentTargetIsTheBuilds() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/Packages/Models/Package.swift")

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(report.project, "App.xcodeproj")
        XCTAssertEqual(report.roots, [], "the project is the root, not the packages under it")
        XCTAssertEqual(vendoredProject?.0, folder("App/App.xcodeproj"))
        XCTAssertEqual(vendoredProject?.1, folder("App/Dependencies"))
        let formula = try String(contentsOf: folder("App").appendingPathComponent("semel.fmla"), encoding: .utf8)
        XCTAssertTrue(formula.contains("include XcodeProjectConverter(path: <App.xcodeproj>, root: <.>, configuration: 'Debug', sdk: 'iphonesimulator').formula"), "got:\n\(formula)")
        let config = try String(contentsOf: folder("App").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(config.contains("swift.compiler.target=arm64-apple-ios18.5-simulator"), "got:\n\(config)")
        XCTAssertFalse(config.contains("clang."), "no C-family source, no clang blocks: \(config)")
        XCTAssertFalse(config.contains("apple.ibToolCompiler"), "no xib, no ibtool block: \(config)")
        XCTAssertEqual(report.ungeneratedSources, [])
    }

    /// The fixture with a Mac app before the iOS one, as NetNewsWire has: each states its
    /// `SDKROOT`, and the Mac one a deployment target of its own.
    private var twoApplicationsFixture: String {
        projectFixture
            .replacingOccurrences(of: "targets = ( T1 );", with: "targets = ( T0, T1 );")
            .replacingOccurrences(of: "IPHONEOS_DEPLOYMENT_TARGET = 18.5;", with: "IPHONEOS_DEPLOYMENT_TARGET = 18.5; SDKROOT = iphoneos;")
            .replacingOccurrences(of: "G1 = { isa = PBXGroup;", with: """
                T0 = { isa = PBXNativeTarget; name = MacApp; productType = "com.apple.product-type.application";
                       buildConfigurationList = CL3; buildPhases = ( ); fileSystemSynchronizedGroups = ( ); packageProductDependencies = ( ); };
                CL3 = { isa = XCConfigurationList; buildConfigurations = ( C3 ); };
                C3 = { isa = XCBuildConfiguration; name = Debug; buildSettings = { MACOSX_DEPLOYMENT_TARGET = 15.2; SDKROOT = macosx;
                       PRODUCT_NAME = App; }; };
                G1 = { isa = PBXGroup;
                """)
    }

    /// B-77. A project with a Mac app and an iOS app builds the one of the platform's
    /// family: the simulator the iOS app, whose deployment target the config carries, and
    /// the Mac the Mac app. `--application` names one when the platform cannot, and the
    /// formula says it to the converter.
    func test_theApplicationBuiltIsTheOneOfThePlatformsFamily() throws {
        try write("Simulator/App.xcodeproj/project.pbxproj", twoApplicationsFixture)
        try write("Mac/App.xcodeproj/project.pbxproj", twoApplicationsFixture)
        try write("Named/App.xcodeproj/project.pbxproj", twoApplicationsFixture)

        let simulator = try Preparation.run(folder: folder("Simulator"), platform: .iosSimulator, steps: steps())
        let mac = try Preparation.run(folder: folder("Mac"), platform: .macos, steps: steps())
        let named = try Preparation.run(folder: folder("Named"), platform: .iosSimulator, application: "App", steps: steps())

        XCTAssertEqual(simulator.application, "App")
        XCTAssertEqual(mac.application, "MacApp")
        XCTAssertEqual(named.application, "App")
        let simulatorConfig = try String(contentsOf: folder("Simulator").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(simulatorConfig.contains("swift.compiler.target=arm64-apple-ios18.5-simulator"), simulatorConfig)
        let macConfig = try String(contentsOf: folder("Mac").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(macConfig.contains("swift.compiler.target=arm64-apple-macosx15.2"), macConfig)
        let simulatorFormula = try String(contentsOf: folder("Simulator").appendingPathComponent("semel.fmla"), encoding: .utf8)
        XCTAssertFalse(simulatorFormula.contains("application:"), simulatorFormula)
        let namedFormula = try String(contentsOf: folder("Named").appendingPathComponent("semel.fmla"), encoding: .utf8)
        XCTAssertTrue(namedFormula.contains("sdk: 'iphonesimulator', application: 'App').formula"), namedFormula)
    }

    /// The fixture's application owning a synchronized `App` folder.
    private var synchronizedAppFixture: String {
        projectFixture
            .replacingOccurrences(of: "G1 = { isa = PBXGroup; children = ( ); sourceTree = \"<group>\"; };",
                                  with: "G1 = { isa = PBXGroup; children = ( SG1 ); sourceTree = \"<group>\"; };\n"
                                      + "SG1 = { isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = \"<group>\"; };")
            .replacingOccurrences(of: "fileSystemSynchronizedGroups = ( )", with: "fileSystemSynchronizedGroups = ( SG1 )")
    }

    /// B-77. An application folder holding Objective-C and a xib gets the clang blocks and
    /// ibtool's, and a gyb template whose output is not there is named with the scheme
    /// pre-action that runs gyb, where the build would fail only where the file is used.
    func test_aProjectsObjectiveCXibsAndUngeneratedSourcesAreSeenBeforeTheBuild() throws {
        try write("App/App.xcodeproj/project.pbxproj", synchronizedAppFixture)
        try write("App/App/Legacy.m", "#import <Foundation/Foundation.h>\n")
        try write("App/App/Base.lproj/Main.xib", "<document/>\n")
        try write("App/App/Keys.swift.gyb", "% secrets = []\n")
        try write("App/App.xcodeproj/xcshareddata/xcschemes/App.xcscheme", """
            <?xml version="1.0" encoding="UTF-8"?>
            <Scheme version = "1.7">
               <BuildAction>
                  <PreActions>
                     <ExecutionAction ActionType = "Xcode.IDEStandardExecutionActionsCore.ExecutionActionType.ShellScriptAction">
                        <ActionContent title = "Generate" scriptText = "gyb -o App/Keys.swift App/Keys.swift.gyb&#10;"/>
                     </ExecutionAction>
                  </PreActions>
               </BuildAction>
            </Scheme>
            """)

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        let config = try String(contentsOf: folder("App").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(config.contains("clang.compiler.target=arm64-apple-ios18.5-simulator"), "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.ibToolCompiler.minimumDeploymentTarget=18.5"), "got:\n\(config)")
        XCTAssertTrue(config.contains("apple.ibToolCompiler.targetDevices=iphone,ipad"), "got:\n\(config)")
        let machine = try String(contentsOf: folder("App").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertTrue(machine.contains("apple.ibToolCompiler.sdkPath=/SDKs/iphonesimulator.sdk"), "got:\n\(machine)")
        // The assetutil that checks a canonical Assets.car is the machine's (B-89).
        XCTAssertTrue(machine.contains("apple.assetCatalogCompiler.assetutilPath=/usr/bin/assetutil"), "got:\n\(machine)")
        XCTAssertEqual(report.ungeneratedSources.map(\.output), ["App/Keys.swift"])
        XCTAssertEqual(report.ungeneratedSources.first?.generatedBy,
                       [SchemePreAction(scheme: "App", title: "Generate", script: "gyb -o App/Keys.swift App/Keys.swift.gyb\n")])
    }

    /// B-77. A Mac project's bundles are signed, so prepare writes codesign's machine block
    /// — the tool and the toolchain's allocator — and nothing of the project's, the
    /// identity being the formula's; a simulator project's formula signs nothing and gets
    /// no block.
    func test_aMacProjectGetsTheSignersMachineBlockAndASimulatorOneDoesNot() throws {
        try write("Mac/App.xcodeproj/project.pbxproj", projectFixture)
        try write("Simulator/App.xcodeproj/project.pbxproj", projectFixture)

        _ = try Preparation.run(folder: folder("Mac"), platform: .macos, steps: steps())
        _ = try Preparation.run(folder: folder("Simulator"), platform: .iosSimulator, steps: steps())

        let machine = try String(contentsOf: folder("Mac").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertTrue(machine.contains("apple.codeSigner.toolDescriptor.name=codesign"), "got:\n\(machine)")
        XCTAssertTrue(machine.contains("apple.codeSigner.codesignAllocatePath=/Toolchain/usr/bin/codesign_allocate"), "got:\n\(machine)")
        let config = try String(contentsOf: folder("Mac").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertFalse(config.contains("apple.codeSigner"), "got:\n\(config)")
        let simulator = try String(contentsOf: folder("Simulator").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertFalse(simulator.contains("apple.codeSigner"), "got:\n\(simulator)")
    }

    func test_twoProjectsInOneFolderIsAnError() throws {
        try write("App/One.xcodeproj/project.pbxproj", projectFixture)
        try write("App/Two.xcodeproj/project.pbxproj", projectFixture)

        XCTAssertThrowsError(try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())) { error in
            XCTAssertTrue("\(error)".contains("One.xcodeproj") && "\(error)".contains("Two.xcodeproj"), "\(error)")
        }
    }

    // MARK: - The xcconfig a project names but does not ship

    /// B-70. A project may name an xcconfig its repository ignores and ship a
    /// `<name>.template` instead; a fresh clone then has the template and not the file,
    /// and the converter reads the missing file as an empty layer. `prepare` puts the
    /// template's copy in place, which is what a first-time Xcode user does by hand.
    func test_aMissingXcconfigTheProjectNamesIsCopiedFromItsTemplate() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/App.xcconfig.template", "BUNDLE_ID_PREFIX = com.example\n")

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        let xcconfig = folder("App").appendingPathComponent("App.xcconfig")
        XCTAssertEqual(try String(contentsOf: xcconfig, encoding: .utf8), "BUNDLE_ID_PREFIX = com.example\n")
        XCTAssertEqual(report.copiedFromTemplate,
                       [.init(file: xcconfig, source: folder("App").appendingPathComponent("App.xcconfig.template"))])
        XCTAssertEqual(report.missingXcconfigs, [])
        XCTAssertEqual(report.undefinedReferences, [], "nothing is missing, so nothing is reported undefined")
    }

    /// Xcode knows no template; the spelling is each repository's. The stem has to match
    /// the file the project names, and the marker is one of a short family, as a trailing
    /// extension or before `.xcconfig` with a dot or a dash.
    func test_aTemplateIsFoundUnderTheCommonSpellings() throws {
        let spellings = ["App.xcconfig.template", "App.xcconfig.example", "App.xcconfig.sample", "App.xcconfig.dist",
                         "App.example.xcconfig", "App-example.xcconfig", "App.template.xcconfig", "App-sample.xcconfig"]

        for (index, spelling) in spellings.enumerated() {
            let app = "App\(index)"
            try write("\(app)/App.xcodeproj/project.pbxproj", projectFixture)
            try write("\(app)/\(spelling)", "BUNDLE_ID_PREFIX = com.example\n")

            let report = try Preparation.run(folder: folder(app), platform: .iosSimulator, steps: steps())

            XCTAssertEqual(report.copiedFromTemplate.map(\.source.lastPathComponent), [spelling])
            XCTAssertEqual(try String(contentsOf: folder(app).appendingPathComponent("App.xcconfig"), encoding: .utf8),
                           "BUNDLE_ID_PREFIX = com.example\n", spelling)
        }
    }

    /// A sibling that only shares the stem is not a template: `App.xcconfig.bak` is
    /// someone's backup, and `AppSecrets.xcconfig` is another file.
    func test_aSiblingOutsideTheFamilyIsNotATemplate() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/App.xcconfig.bak", "BUNDLE_ID_PREFIX = com.old\n")
        try write("App/AppSecrets.xcconfig", "API_KEY = x\n")

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(report.copiedFromTemplate, [])
        XCTAssertEqual(report.missingXcconfigs, [folder("App").appendingPathComponent("App.xcconfig")])
    }

    /// The escape hatch: `--xcconfig App.xcconfig=<file>` names the starting point for a
    /// repository whose spelling the family does not cover. Named, it wins over a template.
    func test_aSourceNamedOnTheCommandLineIsCopiedAndWinsOverATemplate() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/App.xcconfig.template", "BUNDLE_ID_PREFIX = com.example\n")
        try write("Elsewhere/starting-point.xcconfig", "BUNDLE_ID_PREFIX = com.mine\n")

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator,
                                         xcconfigSources: ["App.xcconfig": folder("Elsewhere").appendingPathComponent("starting-point.xcconfig")],
                                         steps: steps())

        XCTAssertEqual(try String(contentsOf: folder("App").appendingPathComponent("App.xcconfig"), encoding: .utf8),
                       "BUNDLE_ID_PREFIX = com.mine\n")
        XCTAssertEqual(report.copiedFromTemplate.map(\.source.lastPathComponent), ["starting-point.xcconfig"])
    }

    func test_aSourceNamedForAFileTheProjectDoesNotNameIsAnError() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("Elsewhere/starting-point.xcconfig", "")

        XCTAssertThrowsError(try Preparation.run(folder: folder("App"), platform: .iosSimulator,
                                                 xcconfigSources: ["Other.xcconfig": folder("Elsewhere").appendingPathComponent("starting-point.xcconfig")],
                                                 steps: steps())) { error in
            XCTAssertTrue("\(error)".contains("Other.xcconfig") && "\(error)".contains("App.xcconfig"), "\(error)")
        }
    }

    func test_aSourceThatIsNotThereIsAnError() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)

        XCTAssertThrowsError(try Preparation.run(folder: folder("App"), platform: .iosSimulator,
                                                 xcconfigSources: ["App.xcconfig": folder("Elsewhere").appendingPathComponent("nope.xcconfig")],
                                                 steps: steps())) { error in
            XCTAssertTrue("\(error)".contains("nope.xcconfig"), "\(error)")
        }
    }

    /// When a named xcconfig is missing and nothing provides it, the report says which
    /// references the project's settings leave undefined — what a two-line file would
    /// have to define — rather than leaving the build to fail on each of them.
    func test_aMissingXcconfigReportsTheReferencesLeftUndefined() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(report.missingXcconfigs, [folder("App").appendingPathComponent("App.xcconfig")])
        XCTAssertEqual(report.undefinedReferences, ["BUNDLE_ID_PREFIX"])
    }

    /// The copy happens before the project is read for its deployment target, so a
    /// template that states one is honoured on the first run, not the second.
    func test_theTemplatesCopyIsReadForTheDeploymentTarget() throws {
        let fixture = projectFixture.replacingOccurrences(of: "IPHONEOS_DEPLOYMENT_TARGET = 18.5; ", with: "")
        try write("App/App.xcodeproj/project.pbxproj", fixture)
        try write("App/App.xcconfig.template", "IPHONEOS_DEPLOYMENT_TARGET = 17.2\n")

        try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        let config = try String(contentsOf: folder("App").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(config.contains("swift.compiler.target=arm64-apple-ios17.2-simulator"), "got:\n\(config)")
    }

    func test_anXcconfigThatIsThereIsNeverReplaced() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/App.xcconfig", "BUNDLE_ID_PREFIX = com.mine\n")
        try write("App/App.xcconfig.template", "BUNDLE_ID_PREFIX = com.example\n")

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(try String(contentsOf: folder("App").appendingPathComponent("App.xcconfig"), encoding: .utf8),
                       "BUNDLE_ID_PREFIX = com.mine\n")
        XCTAssertEqual(report.copiedFromTemplate, [])
        XCTAssertEqual(report.missingXcconfigs, [])
    }

    /// Without a template there is nothing to copy; the report says the file is missing
    /// rather than leaving the build to fail on every reference it would have defined.
    func test_aMissingXcconfigWithoutATemplateIsReportedNotWritten() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)

        let report = try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())

        let xcconfig = folder("App").appendingPathComponent("App.xcconfig")
        XCTAssertFalse(FileManager.default.fileExists(atPath: xcconfig.path))
        XCTAssertEqual(report.copiedFromTemplate, [])
        XCTAssertEqual(report.missingXcconfigs, [xcconfig])
    }

    /// A project that ships its own formula or config has already decided: neither is
    /// replaced, and the run says so instead. The machine file is nobody's decision, so
    /// it is written every time (B-109).
    func test_neverReplacesAFormulaOrConfigThatIsThereAndAlwaysRewritesTheMachineFile() throws {
        try write("Packages/Timeline/Package.swift")
        try write("Packages/semel.fmla", "// mine\n")
        try write("Packages/semel.machine.config", "// stale\n")

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())

        XCTAssertEqual(report.kept.map(\.lastPathComponent), ["semel.fmla"])
        XCTAssertEqual(report.written.map(\.lastPathComponent), ["semel.config", "semel.machine.config"])
        XCTAssertEqual(try String(contentsOf: folder("Packages").appendingPathComponent("semel.fmla"), encoding: .utf8),
                       "// mine\n")
        let machine = try String(contentsOf: folder("Packages").appendingPathComponent("semel.machine.config"), encoding: .utf8)
        XCTAssertTrue(machine.contains("swift.compiler.toolDescriptor.name=swiftc"), "got:\n\(machine)")
    }

    // MARK: - What the build is for

    private func contents(_ relativePath: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// Every run says the platform, the SDK and the target, read back from the config it
    /// wrote.
    func test_aFreshRunReportsThePlatformAndTheTargetItWrote() throws {
        try write("Packages/Timeline/Package.swift")
        try write("Packages/Models/Package.swift")

        let report = try Preparation.run(folder: folder("Packages"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(report.buildsFor, .init(platform: .iosSimulator, sdkVersion: "26.5",
                                               target: "arm64-apple-ios18.0-simulator", config: .written))
        XCTAssertEqual(report.platformLines,
                       ["Platform: ios-simulator, SDK iphonesimulator 26.5, target arm64-apple-ios18.0-simulator (semel.config written)"])
    }

    /// Without `--platform` the config already there decides — not the default — and the
    /// machine file is written for it. A second run changes nothing but the machine file.
    func test_withoutTheFlagTheConfigAlreadyThereIsThePlatform() throws {
        try write("Packages/Timeline/Package.swift")
        _ = try Preparation.run(folder: folder("Packages"), platform: .iosSimulator, steps: steps())
        let formula = try contents("Packages/semel.fmla")
        let config  = try contents("Packages/semel.config")

        let report = try Preparation.run(folder: folder("Packages"), platform: nil, steps: steps())

        XCTAssertEqual(report.buildsFor, .init(platform: .iosSimulator, sdkVersion: "26.5",
                                               target: "arm64-apple-ios18.0-simulator", config: .alreadyThere))
        XCTAssertEqual(report.platformLines,
                       ["Platform: ios-simulator, SDK iphonesimulator 26.5, target arm64-apple-ios18.0-simulator "
                        + "(from the semel.config already there)"])
        XCTAssertEqual(try contents("Packages/semel.fmla"), formula)
        XCTAssertEqual(try contents("Packages/semel.config"), config)
        XCTAssertTrue(try contents("Packages/semel.machine.config").contains("swift.compiler.sdk=iphonesimulator"))
    }

    /// No flag and nothing there: the default, which the line names.
    func test_withoutTheFlagOrAConfigThePlatformIsMacOS() throws {
        try write("Packages/Models/Package.swift")

        let report = try Preparation.run(folder: folder("Packages"), platform: nil, steps: steps())

        XCTAssertEqual(report.buildsFor?.platform, .macos)
        XCTAssertEqual(report.platformLines,
                       ["Platform: macos, SDK macosx 26.5, target arm64-apple-macosx26.5 (semel.config written)"])
    }

    func test_aFlagThatMatchesTheConfigIsNoError() throws {
        try write("Packages/Timeline/Package.swift")
        _ = try Preparation.run(folder: folder("Packages"), platform: .iosSimulator, steps: steps())

        let report = try Preparation.run(folder: folder("Packages"), platform: .iosSimulator, steps: steps())

        XCTAssertEqual(report.buildsFor?.config, .alreadyThere)
        XCTAssertEqual(report.buildsFor?.target, "arm64-apple-ios18.0-simulator")
    }

    /// A `--platform` the config already there does not hold stops the run before anything
    /// is vendored or written, naming the file, both platforms and the remedy.
    func test_aFlagThatDisagreesWithTheConfigIsAnErrorAndWritesNothing() throws {
        try write("Packages/Timeline/Package.swift")
        _ = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())
        let machine = try contents("Packages/semel.machine.config")
        var vendored = false

        XCTAssertThrowsError(try Preparation.run(folder: folder("Packages"), platform: .iosSimulator,
                                                 steps: steps(vendored: { _, _ in
                                                     vendored = true
                                                     return []
                                                 }))) { error in
            let config = folder("Packages").appendingPathComponent("semel.config")
            let held = HeldPlatform(file: config, setting: .target("arm64-apple-macosx26.5"))
            XCTAssertEqual(error as? PlatformConflict, .flagDisagrees(asked: .iosSimulator, held: [held], disagreeing: [held]))
            XCTAssertEqual("\(error)",
                           "\(config.path) holds target arm64-apple-macosx26.5, which is macos, and --platform asks for "
                           + "ios-simulator; delete semel.config to write it for ios-simulator, or omit --platform to keep macos")
        }
        XCTAssertFalse(vendored)
        XCTAssertEqual(try contents("Packages/semel.machine.config"), machine)
    }

    /// A project formula's converter `sdk:` holds a platform too: a flag it disagrees with
    /// is an error, and the report names the converter's SDK.
    func test_aProjectFormulaForAnotherSDKIsAnError() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/semel.fmla", GeneratedFiles.formula(project: "App.xcodeproj", platform: .macos))

        XCTAssertThrowsError(try Preparation.run(folder: folder("App"), platform: .iosSimulator, steps: steps())) { error in
            let formula = folder("App").appendingPathComponent("semel.fmla")
            XCTAssertEqual("\(error)",
                           "\(formula.path) gives its converter sdk 'macosx', which is macos, and --platform asks for "
                           + "ios-simulator; delete semel.fmla to write it for ios-simulator, or omit --platform to keep macos")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder("App").appendingPathComponent("semel.config").path))

        let report = try Preparation.run(folder: folder("App"), platform: nil, steps: steps())

        XCTAssertEqual(report.buildsFor?.platform, .macos)
        XCTAssertEqual(report.buildsFor?.converterSDK, .init(sdk: "macosx", formula: .alreadyThere))
        XCTAssertEqual(report.platformLines.last, "Converter: sdk macosx (from the semel.fmla already there)")
    }

    /// A config and a formula that disagree leave no platform to keep without the flag.
    func test_aConfigAndAFormulaThatDisagreeAreAnErrorWithoutTheFlag() throws {
        try write("App/App.xcodeproj/project.pbxproj", projectFixture)
        try write("App/semel.fmla", GeneratedFiles.formula(project: "App.xcodeproj", platform: .macos))
        try write("App/semel.config", "swift.compiler.target=arm64-apple-ios18.5-simulator\n")

        XCTAssertThrowsError(try Preparation.run(folder: folder("App"), platform: nil, steps: steps())) { error in
            guard case .noOnePlatformHeld(let held)? = error as? PlatformConflict else {
                return XCTFail("got \(error)")
            }
            XCTAssertEqual(held.map(\.platform), [.iosSimulator, .macos])
        }
    }

    func test_theConfigsTargetAndTheFormulasSDKAreReadBack() {
        XCTAssertEqual(GeneratedFiles.target(inProjectConfig: """
            // a comment
            // swift.compiler.target=arm64-apple-macosx14.0
            apple.assetCatalogCompiler.platform=iphonesimulator
            swift.compiler.target=arm64-apple-ios17.0-simulator
            """), "arm64-apple-ios17.0-simulator")
        XCTAssertNil(GeneratedFiles.target(inProjectConfig: "clang.compiler.cStandard=gnu11\n"))
        XCTAssertEqual(GeneratedFiles.converterSDK(inFormula: GeneratedFiles.formula(project: "App.xcodeproj", platform: .iosSimulator,
                                                                                     application: "App")),
                       "iphonesimulator")
        XCTAssertEqual(GeneratedFiles.converterSDK(inFormula: "include XcodeProjectConverter(path: <A.xcodeproj>, sdk: \"macosx\").formula"),
                       "macosx")
        XCTAssertNil(GeneratedFiles.converterSDK(inFormula: "// include XcodeProjectConverter(sdk: 'macosx').formula\n"))
        XCTAssertNil(GeneratedFiles.converterSDK(inFormula: "include SwiftFormulaConverter(path: <.>, root: <.>).formula\n"))
    }

    /// No manifest declares a macOS version, so the SDK's own version is the deployment
    /// version — everything the SDK has is allowed.
    func test_fallsBackToTheSDKVersionWhenNoPackageDeclaresOne() throws {
        try write("Packages/Models/Package.swift")

        _ = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())

        let config = try String(contentsOf: folder("Packages").appendingPathComponent("semel.config"), encoding: .utf8)
        XCTAssertTrue(config.contains("swift.compiler.target=arm64-apple-macosx26.5"), "got:\n\(config)")
    }

    func test_aFolderWithNoPackageIsAnError() {
        XCTAssertThrowsError(try Preparation.run(folder: root, platform: .macos, steps: steps()))
    }

    /// The folder itself can be the package, as for a single-package repository.
    func test_theFolderItselfCanBeTheOnlyRoot() throws {
        try write("Package.swift")

        let report = try Preparation.run(folder: root, platform: .macos, steps: steps())

        XCTAssertEqual(report.roots.map(\.folder), [root])
        let formula = try String(contentsOf: root.appendingPathComponent("semel.fmla"), encoding: .utf8)
        XCTAssertTrue(formula.contains("include package(p: <.>)"), "got:\n\(formula)")
    }

    // MARK: - Locks (B-06)

    /// A vendoring step that copies one package, GRDB, the way the live one does, with the
    /// pin its resolved file gives.
    private func vendoringGRDB(files: [String: String]) -> ([URL], URL) throws -> [Vendoring.Copied] {
        { _, into in
            let destination = into.appendingPathComponent("GRDB.swift", isDirectory: true)
            for (path, content) in files {
                try self.write(Preparation.relativePath(of: destination.appendingPathComponent(path), under: self.root), content)
            }
            return [Vendoring.Copied(name: "GRDB.swift", source: destination, destination: destination,
                                     pin: .init(origin: "https://github.com/groue/GRDB.swift.git", version: "7.11.1",
                                                revision: "b83108d10f42680d78f23fe4d4d80fc88dab3212"))]
        }
    }

    func test_writesALockBesideEachVendoredCopy() throws {
        try write("Packages/App/Package.swift")
        let vendoring = vendoringGRDB(files: ["Package.swift": "// grdb\n", "GRDB/Database.swift": "class Database {}\n"])

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps(vendored: vendoring))

        let lockFile = folder("Packages/Dependencies").appendingPathComponent("GRDB.swift.semel-lock")
        XCTAssertEqual(report.locks, [lockFile])
        let lock = try DependencyLock.parse(try String(contentsOf: lockFile, encoding: .utf8))
        XCTAssertEqual(lock, DependencyLock(contentRoot: try FolderContentRoot.root(ofFolderAt: folder("Packages/Dependencies/GRDB.swift")),
                                            fold:        FolderContentRoot.formatTag,
                                            version:     "7.11.1",
                                            revision:    "b83108d10f42680d78f23fe4d4d80fc88dab3212",
                                            origin:      "https://github.com/groue/GRDB.swift.git"))
    }

    /// A rerun vendors again and locks what it copied, so a lock never describes the copy
    /// before this one.
    func test_aRerunRewritesTheLockForWhatItCopied() throws {
        try write("Packages/App/Package.swift")
        let lockFile = folder("Packages/Dependencies").appendingPathComponent("GRDB.swift.semel-lock")
        _ = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                steps: steps(vendored: vendoringGRDB(files: ["Package.swift": "// 7.11.1\n"])))
        let first = try String(contentsOf: lockFile, encoding: .utf8)

        _ = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                steps: steps(vendored: vendoringGRDB(files: ["Package.swift": "// 7.12.0\n"])))

        let second = try DependencyLock.parse(try String(contentsOf: lockFile, encoding: .utf8))
        XCTAssertNotEqual(try DependencyLock.parse(first).contentRoot, second.contentRoot)
        XCTAssertEqual(second.contentRoot, try FolderContentRoot.root(ofFolderAt: folder("Packages/Dependencies/GRDB.swift")))
    }

    /// Two roots can both resolve one name into the one folder; the later copy stays, and
    /// the one lock is taken over it with its pin.
    func test_aNameVendoredTwiceIsLockedOnceWithTheLaterPin() throws {
        let destination = folder("Packages/Dependencies/Nuke")
        try write("Packages/Dependencies/Nuke/Package.swift", "// nuke\n")
        let copies = [Vendoring.Copied(name: "Nuke", source: destination, destination: destination,
                                       pin: .init(origin: "https://github.com/kean/Nuke.git", version: "12.0.0", revision: "a")),
                      Vendoring.Copied(name: "Nuke", source: destination, destination: destination,
                                       pin: .init(origin: "https://github.com/kean/Nuke.git", version: "12.1.0", revision: "b"))]

        let locks = try Preparation.writeLocks(for: copies)

        XCTAssertEqual(locks.count, 1)
        XCTAssertEqual(try DependencyLock.parse(try String(contentsOf: try XCTUnwrap(locks.first), encoding: .utf8)).version,
                       "12.1.0")
    }

    func test_nothingVendoredWritesNoLock() throws {
        try write("Packages/App/Package.swift")

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: steps())

        XCTAssertEqual(report.locks, [])
    }

    // MARK: - Only what moved (B-138)

    private let grdbPin = Vendoring.Pin(origin: "https://github.com/groue/GRDB.swift.git", version: "6.29.3",
                                        revision: "b83108d10f42680d78f23fe4d4d80fc88dab3212")
    private let nukePin = Vendoring.Pin(origin: "https://github.com/kean/Nuke.git", version: "12.8.0",
                                        revision: "0f4d2e9a7c1b3d5e6f708192a3b4c5d6e7f80912")

    /// Resolution faked as what it leaves — a checkout per package, with the files given,
    /// and the pins — and the real copy step run over it, so what is left and what is
    /// copied is decided as `prepare` decides it.
    private func resolving(_ checkouts: [String: [String: String]],
                           pins: [String: Vendoring.Pin]) -> ([URL], URL, Vendoring.ReadManifestFacts) throws -> [Vendoring.Copied] {
        { _, into, manifestFacts in
            let resolved = self.folder("resolved")
            try? FileManager.default.removeItem(at: resolved)
            for (name, files) in checkouts {
                for (path, content) in files {
                    try self.write("resolved/checkouts/\(name)/\(path)", content)
                }
            }
            return try Vendoring.copyCheckouts(from: resolved.appendingPathComponent("checkouts", isDirectory: true), into: into,
                                               pins: pins, manifestFacts: manifestFacts)
        }
    }

    private func lockData(_ name: String) throws -> Data {
        try Data(contentsOf: folder("Packages/Dependencies").appendingPathComponent("\(name).semel-lock"))
    }

    private let twoCheckouts = ["GRDB.swift": ["Package.swift": "// grdb 6.29.3\n", "GRDB/Database.swift": "class Database {}\n"],
                                "Nuke": ["Package.swift": "// nuke\n"]]

    func test_aSecondPrepareLeavesEveryCopyAndLockAndSaysSo() throws {
        try write("Packages/App/Package.swift")
        let pins = ["GRDB.swift": grdbPin, "Nuke": nukePin]
        let first = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                        steps: steps(vendoredChecking: resolving(twoCheckouts, pins: pins)))
        XCTAssertEqual(first.revendored, [.init(name: "GRDB.swift", reason: .absent, pin: grdbPin),
                                          .init(name: "Nuke", reason: .absent, pin: nukePin)])
        XCTAssertEqual(first.vendoringLines, ["GRDB.swift 6.29.3, vendored", "Nuke 12.8.0, vendored"])
        let locksBefore = try ["GRDB.swift", "Nuke"].map(lockData)

        let second = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                         steps: steps(vendoredChecking: resolving(twoCheckouts, pins: pins)))

        XCTAssertEqual(second.revendored, [])
        XCTAssertEqual(second.unchanged, ["GRDB.swift", "Nuke"])
        XCTAssertEqual(second.locks, [], "no lock is written for a copy left as it was")
        XCTAssertEqual(try ["GRDB.swift", "Nuke"].map(lockData), locksBefore)
        XCTAssertEqual(second.vendoringLines, ["2 unchanged"])
    }

    func test_aMovedPinIsReVendoredAndRelockedAlone() throws {
        try write("Packages/App/Package.swift")
        _ = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                steps: steps(vendoredChecking: resolving(twoCheckouts, pins: ["GRDB.swift": grdbPin, "Nuke": nukePin])))
        let grdbLock = try DependencyLock.parse(String(decoding: try lockData("GRDB.swift"), as: UTF8.self))
        let nukeLock = try lockData("Nuke")
        var moved = twoCheckouts
        moved["GRDB.swift"]?["Package.swift"] = "// grdb 7.0.0\n"
        let grdbSeven = Vendoring.Pin(origin: grdbPin.origin, version: "7.0.0", revision: "1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d")

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                         steps: steps(vendoredChecking: resolving(moved, pins: ["GRDB.swift": grdbSeven, "Nuke": nukePin])))

        XCTAssertEqual(report.revendored, [.init(name: "GRDB.swift", reason: .pinMoved(grdbLock), pin: grdbSeven)])
        XCTAssertEqual(report.unchanged, ["Nuke"])
        XCTAssertEqual(report.locks, [folder("Packages/Dependencies").appendingPathComponent("GRDB.swift.semel-lock")])
        XCTAssertEqual(report.vendoringLines, ["GRDB.swift 6.29.3 → 7.0.0, re-vendored", "1 unchanged"])
        XCTAssertEqual(try lockData("Nuke"), nukeLock)
        let relocked = try DependencyLock.parse(String(decoding: try lockData("GRDB.swift"), as: UTF8.self))
        XCTAssertEqual(relocked.version, "7.0.0")
        XCTAssertEqual(relocked.contentRoot, try FolderContentRoot.root(ofFolderAt: folder("Packages/Dependencies/GRDB.swift")))
    }

    /// The checksums compared are the ones the copy's manifest names, read through the same
    /// summary `prepare` takes of every vendored package; a lock that records others is
    /// taken again with the manifest's.
    func test_aLockWhoseChecksumIsNotTheManifestsIsReVendored() throws {
        try write("Packages/App/Package.swift")
        let sparklePin = Vendoring.Pin(origin: "https://github.com/sparkle-project/Sparkle", version: "2.6.0", revision: "5e1f")
        let sparkle = ["Sparkle": ["Package.swift": "// swift-tools-version: 5.9\n// sparkle\n"]]
        let binaryTargets = ["Sparkle": [PackageSummary.BinaryTarget(name: "Sparkle", checksum: "4d5de3d3")]]
        let sparkleSteps = steps(vendoredChecking: resolving(sparkle, pins: ["Sparkle": sparklePin]), binaryTargets: binaryTargets)
        _ = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: sparkleSteps)
        XCTAssertEqual(try Preparation.run(folder: folder("Packages"), platform: .macos, steps: sparkleSteps).unchanged, ["Sparkle"])
        let lockFile = folder("Packages/Dependencies").appendingPathComponent("Sparkle.semel-lock")
        var edited = try DependencyLock.parse(try String(contentsOf: lockFile, encoding: .utf8))
        edited.artifacts = ["Sparkle": "00000000"]
        try edited.text.write(to: lockFile, atomically: true, encoding: .utf8)

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos, steps: sparkleSteps)

        XCTAssertEqual(report.revendored, [.init(name: "Sparkle", reason: .artifactsDiffer(edited), pin: sparklePin)])
        XCTAssertEqual(try DependencyLock.parse(try String(contentsOf: lockFile, encoding: .utf8)).artifacts, ["Sparkle": "4d5de3d3"])
    }

    /// Each reason a copy is made again reads as one line naming the package and what it
    /// is now.
    func test_eachReasonForACopyReadsAsOneLine() {
        let lock = DependencyLock(contentRoot: "00", fold: FolderContentRoot.formatTag, version: "6.29.3",
                                  revision: "b83108d10f42680d78f23fe4d4d80fc88dab3212", origin: grdbPin.origin)
        let branchLock = DependencyLock(contentRoot: "00", fold: FolderContentRoot.formatTag, version: nil,
                                        revision: "0123abcd0123", origin: nukePin.origin)
        let branchPin = Vendoring.Pin(origin: nukePin.origin, version: nil, revision: "4567cdef4567")
        let fork = Vendoring.Pin(origin: "https://example.com/fork/GRDB.swift.git", version: "6.29.3", revision: "b831")
        let retag = Vendoring.Pin(origin: grdbPin.origin, version: "6.29.3", revision: "fedcba9876")
        var oldFold = lock
        oldFold.fold = "content-root-2"
        let cases: [(PrepareReport.Revendored, String)] = [
            (.init(name: "GRDB.swift", reason: .absent, pin: grdbPin), "GRDB.swift 6.29.3, vendored"),
            (.init(name: "Local", reason: .absent, pin: nil), "Local, vendored"),
            (.init(name: "GRDB.swift", reason: .lockMissing, pin: grdbPin), "GRDB.swift 6.29.3, re-vendored: the copy had no lock"),
            (.init(name: "GRDB.swift", reason: .lockUnreadable(.missingKey("fold")), pin: grdbPin),
             "GRDB.swift 6.29.3, re-vendored: its lock could not be read (there is no 'fold' line)"),
            (.init(name: "GRDB.swift", reason: .foldChanged(oldFold), pin: grdbPin),
             "GRDB.swift 6.29.3, re-vendored: its lock was folded as content-root-2, and this prepare folds as \(FolderContentRoot.formatTag)"),
            (.init(name: "GRDB.swift", reason: .artifactsDiffer(lock), pin: grdbPin),
             "GRDB.swift 6.29.3, re-vendored: its lock's binary-target checksums are not its manifest's"),
            (.init(name: "GRDB.swift", reason: .contentDiffers(lock), pin: grdbPin),
             "GRDB.swift 6.29.3, re-vendored: the copy had changed since its lock was written"),
            (.init(name: "Nuke", reason: .pinMoved(branchLock), pin: branchPin), "Nuke 0123abc → 4567cde, re-vendored"),
            (.init(name: "GRDB.swift", reason: .pinMoved(lock), pin: fork),
             "GRDB.swift https://github.com/groue/GRDB.swift.git → https://example.com/fork/GRDB.swift.git, re-vendored"),
            (.init(name: "GRDB.swift", reason: .pinMoved(lock), pin: retag), "GRDB.swift 6.29.3 b83108d → fedcba9, re-vendored"),
        ]
        for (revendored, line) in cases {
            XCTAssertEqual(PrepareReport.line(for: revendored), line)
        }
        var report = PrepareReport()
        XCTAssertEqual(report.vendoringLines, [], "nothing vendored says nothing here; the caller says there was nothing")
        report.unchanged = ["Nuke"]
        XCTAssertEqual(report.vendoringLines, ["1 unchanged"])
    }

    // MARK: - Binary targets (B-77)

    /// `ditto -c -k --keepParent`, as a framework's zip is made: the folder inside the zip.
    private func zip(_ relativeFolder: String, to relativeZip: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--keepParent", folder(relativeFolder).path, root.appendingPathComponent(relativeZip).path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try FileManager.default.removeItem(at: folder(relativeFolder))
    }

    /// A vendored package whose `.binaryTarget(path:)` is a zip: `prepare` unzips it into
    /// the copy's `semel-artifacts/<Target>`, where the converter reads it, before the lock
    /// is taken — so the lock is over the unzipped framework as the build will push it.
    func test_aPathZipIsUnzippedIntoSemelArtifactsAndTheLockCoversIt() throws {
        try write("Packages/App/Package.swift")
        let vendoring: ([URL], URL) throws -> [Vendoring.Copied] = { _, into in
            let destination = into.appendingPathComponent("Tiny", isDirectory: true)
            try self.write("Packages/Dependencies/Tiny/Package.swift")
            try self.write("Packages/Dependencies/Tiny/Tiny.xcframework/Info.plist", "<plist/>\n")
            try self.write("Packages/Dependencies/Tiny/Tiny.xcframework/macos-arm64/Tiny.framework/Tiny", "binary\n")
            try self.zip("Packages/Dependencies/Tiny/Tiny.xcframework", to: "Packages/Dependencies/Tiny/Tiny.xcframework.zip")
            return [Vendoring.Copied(name: "Tiny", source: destination, destination: destination)]
        }

        let report = try Preparation.run(folder: folder("Packages"), platform: .macos,
                                         steps: steps(vendored: vendoring,
                                                      binaryTargets: ["Tiny": [.init(name: "Tiny", path: "Tiny.xcframework.zip")]]))

        let artifact = folder("Packages/Dependencies/Tiny/semel-artifacts/Tiny")
        XCTAssertEqual(try String(contentsOf: artifact.appendingPathComponent("Tiny.xcframework/macos-arm64/Tiny.framework/Tiny"),
                                  encoding: .utf8), "binary\n")
        XCTAssertEqual(report.unzippedArtifacts, [folder("Packages/Dependencies/Tiny").appendingPathComponent("Tiny.xcframework.zip")])
        XCTAssertEqual(report.artifacts, [artifact])
        let lockFile = folder("Packages/Dependencies").appendingPathComponent("Tiny.semel-lock")
        let lock = try DependencyLock.parse(try String(contentsOf: lockFile, encoding: .utf8))
        XCTAssertEqual(lock.contentRoot, try FolderContentRoot.root(ofFolderAt: folder("Packages/Dependencies/Tiny")))
        try FileManager.default.removeItem(at: folder("Packages/Dependencies/Tiny/semel-artifacts"))
        XCTAssertNotEqual(lock.contentRoot, try FolderContentRoot.root(ofFolderAt: folder("Packages/Dependencies/Tiny")),
                          "the lock is over the copy with its artifact in it")
    }

    /// What resolution downloaded for a checkout — SwiftPM's `artifacts/<identity>/<Target>`,
    /// the identity lowercased — goes into the copy's `semel-artifacts/<Target>`. A remote
    /// URL needs HTTPS, which a test cannot serve, so this pins the layout, not the download.
    func test_aCheckoutsDownloadedArtifactIsCopiedIntoItsCopy() throws {
        try write("resolved/checkouts/Sparkle/Package.swift", "// sparkle\n")
        try write("resolved/artifacts/sparkle/Sparkle/Sparkle.xcframework/Info.plist", "<plist/>\n")
        try write("resolved/artifacts/zip/Zip/Zip.xcframework/Info.plist", "<plist/>\n")

        let copied = try Vendoring.copyCheckouts(from: folder("resolved/checkouts"), into: folder("Dependencies"),
                                                 artifacts: folder("resolved/artifacts"), manifestFacts: { _ in Vendoring.ManifestFacts() })

        XCTAssertEqual(copied.map(\.name), ["Sparkle"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: folder("Dependencies/Sparkle/semel-artifacts/Sparkle/Sparkle.xcframework/Info.plist").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder("Dependencies/Sparkle/semel-artifacts/Zip").path),
                       "another package's artifact stays out")
    }

    /// Sparkle's zip holds its tools, changelog, licence and a sample appcast beside the
    /// `.xcframework`; only the `.xcframework` is kept, so only it is pushed and locked, and
    /// the lock is over the copy as the build pushes it (B-77).
    func test_onlyTheXCFrameworkOfADownloadIsKeptAndLocked() throws {
        try write("resolved/checkouts/Sparkle/Package.swift", "// sparkle\n")
        for file in ["Sparkle.xcframework/Info.plist", "Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Sparkle",
                     "bin/generate_appcast", "bin/old_dsa_scripts/sign_update", "CHANGELOG", "INSTALL", "LICENSE", "SampleAppcast.xml"] {
            try write("resolved/artifacts/sparkle/Sparkle/\(file)", "\(file)\n")
        }

        let copied = try Vendoring.copyCheckouts(from: folder("resolved/checkouts"), into: folder("Dependencies"),
                                                 artifacts: folder("resolved/artifacts"), manifestFacts: { _ in Vendoring.ManifestFacts() })
        let lock = try DependencyLock.parse(try String(contentsOf: try Vendoring.writeLock(for: try XCTUnwrap(copied.first)), encoding: .utf8))

        let artifact = folder("Dependencies/Sparkle/semel-artifacts/Sparkle")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: artifact.path), ["Sparkle.xcframework"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifact.appendingPathComponent("Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Sparkle").path))
        try write("expected/Sparkle/Package.swift", "// sparkle\n")
        for file in ["Sparkle.xcframework/Info.plist", "Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework/Sparkle"] {
            try write("expected/Sparkle/semel-artifacts/Sparkle/\(file)", "\(file)\n")
        }
        XCTAssertEqual(lock.contentRoot, try FolderContentRoot.root(ofFolderAt: folder("expected/Sparkle")),
                       "the lock is over the package and the framework, and nothing else of the zip")
    }

    /// The same for a `path:` zip, and an `.xcframework` named for its target is the one
    /// kept when a zip holds another; a folder holding none is left as it is, for the
    /// converter to say what it holds instead.
    func test_onlyTheTargetsXCFrameworkOfAZipIsKept() throws {
        try write("Kit/Other.xcframework/Info.plist", "<plist/>\n")
        try write("Kit/Tiny.xcframework/Info.plist", "<plist/>\n")
        try write("Kit/README.md", "read me\n")
        // What the folder holds at the zip's top, as Sparkle's zip holds its framework.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", folder("Kit").path, root.appendingPathComponent("Kit.zip").path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try write("Package/Package.swift")

        try Vendoring.unzipArtifact(root.appendingPathComponent("Kit.zip"), target: "Tiny", into: folder("Package"))

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder("Package/semel-artifacts/Tiny").path), ["Tiny.xcframework"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder("Package/semel-artifacts/Tiny/Tiny.xcframework/Info.plist").path))

        try write("Bundle/Tool.artifactbundle/info.json", "{}\n")
        try write("Bundle/NOTES", "notes\n")
        try Vendoring.keepOnlyTheXCFramework(in: folder("Bundle"), target: "Tool")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder("Bundle").path).sorted(), ["NOTES", "Tool.artifactbundle"])
    }

    /// The lock records each binary target's checksum beside the pin; recorded, not checked.
    func test_theLockRecordsABinaryTargetsChecksum() throws {
        let destination = folder("Packages/Dependencies/Sparkle")
        try write("Packages/Dependencies/Sparkle/Package.swift", "// sparkle\n")
        let summary = PackageSummary(name: "Sparkle", folder: destination, pathDependencies: [], platforms: [:],
                                     binaryTargets: [.init(name: "Sparkle", checksum: "4d5de3d3")])

        let locks = try Preparation.writeLocks(for: [Vendoring.Copied(name: "Sparkle", source: destination, destination: destination)],
                                               summaries: [summary])

        let text = try String(contentsOf: try XCTUnwrap(locks.first), encoding: .utf8)
        XCTAssertTrue(text.contains("\nartifacts  Sparkle=4d5de3d3\n"), text)
        XCTAssertEqual(try DependencyLock.parse(text).artifacts, ["Sparkle": "4d5de3d3"])
    }

    /// `dump-package` names a binary target's `path:`, or its `url:` and `checksum:`.
    func test_theSummaryNamesTheBinaryTargets() throws {
        let json = """
            {"name": "Kit", "targets": [
              {"name": "Local", "type": "binary", "path": "Local.xcframework.zip"},
              {"name": "Remote", "type": "binary", "url": "https://example.com/Remote.zip", "checksum": "abc"},
              {"name": "Kit", "type": "regular"}
            ]}
            """

        let summary = try PackageScan.summary(fromDumpPackageJSON: Data(json.utf8), folder: folder("Kit"))

        XCTAssertEqual(summary.binaryTargets, [.init(name: "Local", path: "Local.xcframework.zip"),
                                               .init(name: "Remote", checksum: "abc")])
        XCTAssertEqual(summary.targets.count, 1)
    }
}
