//
//  AppleTargetEmitter.swift
//  SemelApple
//
//  An `AppleTarget` as formula text: the same nodes a hand-written formula names, arranged
//  the way Xcode would arrange the target's build — its compiles, its link, its bundle laid
//  out for the platform, its resources, its Info.plist, its signature. Pure values in,
//  text out; the front ends that resolve a project format into targets, and the converter
//  nodes that own the wires, are `XcodeFormulaEmitter`/`XcodeProjectConverter` and
//  SemelTuist's `TuistProjectConverter` (decision 1 of the Tuist design).

import Foundation
import SemelNodeKit

public struct AppleTargetEmitter {

    /// The build the formula is for.
    public struct Build: Sendable {
        /// `input:/repo`: where `semel.config`, `semel.machine.config` and `Dependencies/`
        /// live.
        public let root: String
        public let configuration: String
        /// `iphonesimulator`, `iphoneos`, `macosx`.
        public let sdk: String
        /// `clang.preprocessor.explicitModules`, as the project's config says it, true unless
        /// it says `false`: an Objective-C compile then loads the `.pcm` files its
        /// preprocessor built, and is wired to no module or framework tree (#276).
        public let explicitModules: Bool

        public init(root: String, configuration: String, sdk: String, explicitModules: Bool) {
            self.root            = root
            self.configuration   = configuration
            self.sdk             = sdk
            self.explicitModules = explicitModules
        }
    }

    let build: Build

    public init(build: Build) {
        self.build = build
    }

    /// What a target's settings ask of its executable's symbols, as Xcode's: a dSYM where
    /// `DEBUG_INFORMATION_FORMAT` is `dwarf-with-dsym`, and the executable stripped, in
    /// `STRIP_STYLE`, when the build installs (`DEPLOYMENT_POSTPROCESSING=YES`, which
    /// `xcodebuild archive` sets, as a release formula's `buildSettings` does) and
    /// `STRIP_INSTALLED_PRODUCT` is not `NO`.
    static func debugSymbols(_ settings: XcodeBuildSettings) -> (makesDSYM: Bool, strips: Bool, style: String) {
        let makesDSYM = settings["DEBUG_INFORMATION_FORMAT"] == "dwarf-with-dsym" && settings["GCC_GENERATE_DEBUGGING_SYMBOLS"] != "NO"
        let strips = settings["DEPLOYMENT_POSTPROCESSING"] == "YES" && settings["STRIP_INSTALLED_PRODUCT"] != "NO"
        return (makesDSYM, strips, settings["STRIP_STYLE"].flatMap { $0.isEmpty ? nil : $0 } ?? "all")
    }

    /// What the configuration asks of a target's Swift code generation, as Xcode's settings
    /// say it: `SWIFT_OPTIMIZATION_LEVEL` as `optimisationLevel`, a whole-module compile where
    /// `SWIFT_COMPILATION_MODE` is `wholemodule`, and `-g` where a dSYM is made
    /// (`DEBUG_INFORMATION_FORMAT` `dwarf-with-dsym`). Literals, over the project's config:
    /// a Release build is optimised whatever the config chooses for development builds, batch
    /// among it. `-Onone`, Debug's, is left unsaid, the compiler's own default, so a Debug
    /// build's compiles stay as they were; so is Debug's `dwarf`, for now: DWARF in a Debug
    /// build's objects is for a debugger, and costs every development compile.
    static func swiftCodeGeneration(_ settings: XcodeBuildSettings) -> [String: String] {
        var literals: [String: String] = [:]
        switch settings["SWIFT_OPTIMIZATION_LEVEL"] {
        case "-O": literals["optimisationLevel"] = "speed"
        case "-Osize": literals["optimisationLevel"] = "size"
        default: break
        }
        if settings["SWIFT_COMPILATION_MODE"] == "wholemodule" {
            literals["compilationMode"] = "wholeModule"
        }
        if settings["DEBUG_INFORMATION_FORMAT"] == "dwarf-with-dsym" && settings["GCC_GENERATE_DEBUGGING_SYMBOLS"] != "NO" {
            literals["debugInformation"] = "true"
        }
        return literals
    }

    /// Where the parts of a bundle go, by platform (B-77). An iOS bundle is flat: the
    /// executable, the Info.plist and every resource at its root, extensions under
    /// `PlugIns/`. A macOS bundle has a `Contents/` with `MacOS/` for the executable,
    /// `Resources/` for everything copied or compiled, `PlugIns/` for extensions, and the
    /// Info.plist directly in it.
    struct BundleLayout {
        let isShallow: Bool
        /// Whether the bundle is assembled as one tree and signed: a Mac's ad-hoc (B-77), a
        /// device's with a certificate and its provisioning profile (B-172). A simulator's is
        /// left as the products it is made of, unsigned, since the simulator runs it so.
        let isSigned: Bool

        init(sdk: String) {
            isShallow = !sdk.hasPrefix("macosx")
            isSigned  = !isShallow || sdk == "iphoneos"
        }

        // Each place relative to the bundle, then under a bundle's own path.

        func executablePath(named name: String) -> String {
            isShallow ? name : "Contents/MacOS/\(name)"
        }

        var infoPlistPath: String {
            isShallow ? "Info.plist" : "Contents/Info.plist"
        }

        /// Beside the Info.plist, as Xcode writes it.
        var pkgInfoPath: String {
            isShallow ? "PkgInfo" : "Contents/PkgInfo"
        }

        /// The folder of the bundle a copy-files phase copies to, with the phase's own
        /// folder under it — Xcode's `dstSubfolderSpec` as the bundle lays it out — or nil
        /// for a destination outside the bundle: the products folder (16) but for a path
        /// naming a folder of the bundle by its setting, an absolute path (0), and the
        /// rest Xcode no longer offers.
        func folder(forCopyDestination destination: XcodeProject.CopyDestination) -> String? {
            let contents = isShallow ? "" : "Contents/"
            let base: String
            var path = destination.path
            switch destination.subfolderSpec {
            case 1:  base = ""
            case 6:  base = isShallow ? "" : "Contents/MacOS"
            case 7:  base = resourcesFolder
            case 10: base = frameworksFolder
            case 11: base = "\(contents)SharedFrameworks"
            case 12: base = "\(contents)SharedSupport"
            case 13: base = "\(contents)PlugIns"
            case 16:
                // The products folder, which is outside the bundle unless the path names one
                // of the bundle's own folders by its setting: CodeEdit's ExtensionKit
                // extension point goes to `$(EXTENSIONS_FOLDER_PATH)`, `Contents/Extensions`.
                guard let (variable, folder) = bundleFolderVariables(contents: contents).first(where: {
                    path == "$(\($0.0))" || path.hasPrefix("$(\($0.0))/")
                }) else {
                    return nil
                }
                base = folder
                path = String(path.dropFirst("$(\(variable))".count))
            default: return nil
            }
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if path.isEmpty {
                return base
            }
            return base.isEmpty ? path : "\(base)/\(path)"
        }

        /// The settings Xcode names a bundle's folders by, relative to the products folder
        /// (`EXTENSIONS_FOLDER_PATH` is `CodeEdit.app/Contents/Extensions`), each with its
        /// folder in the bundle; the longer names first, as none is a prefix of another.
        func bundleFolderVariables(contents: String) -> [(String, String)] {
            [("UNLOCALIZED_RESOURCES_FOLDER_PATH", resourcesFolder),
             ("SHARED_FRAMEWORKS_FOLDER_PATH", "\(contents)SharedFrameworks"),
             ("SHARED_SUPPORT_FOLDER_PATH", "\(contents)SharedSupport"),
             ("EXECUTABLE_FOLDER_PATH", isShallow ? "" : "Contents/MacOS"),
             ("EXTENSIONS_FOLDER_PATH", "\(contents)Extensions"),
             ("FRAMEWORKS_FOLDER_PATH", frameworksFolder),
             ("CONTENTS_FOLDER_PATH", isShallow ? "" : "Contents"),
             ("PLUGINS_FOLDER_PATH", "\(contents)PlugIns")]
        }

        func resourcePath(at path: String) -> String {
            isShallow ? path : "Contents/Resources/\(path)"
        }

        /// Where the compiled resources are merged: the bundle's root for iOS.
        var resourcesFolder: String {
            isShallow ? "" : "Contents/Resources"
        }

        func plugInPath(named name: String) -> String {
            isShallow ? "PlugIns/\(name)" : "Contents/PlugIns/\(name)"
        }

        /// Where a binary target's frameworks are embedded (B-77).
        var frameworksFolder: String {
            isShallow ? "Frameworks" : "Contents/Frameworks"
        }

        func executable(in bundle: String, named name: String) -> String {
            "\(bundle)/\(executablePath(named: name))"
        }

        func infoPlist(in bundle: String) -> String {
            "\(bundle)/\(infoPlistPath)"
        }

        func resource(in bundle: String, at path: String) -> String {
            "\(bundle)/\(resourcePath(at: path))"
        }

        /// The tree product the compiled resources are merged into, with its trailing slash.
        func resourcesTree(in bundle: String) -> String {
            Self.treeProduct(in: bundle, folder: resourcesFolder)
        }

        func plugIn(in bundle: String, named name: String) -> String {
            "\(bundle)/\(plugInPath(named: name))"
        }

        /// The tree product a binary target's frameworks are embedded under, with its
        /// trailing slash (B-77).
        func frameworksTree(in bundle: String) -> String {
            Self.treeProduct(in: bundle, folder: frameworksFolder)
        }

        /// `Hello.app/` for the root, `Hello.app/Frameworks/` for a folder in it.
        static func treeProduct(in bundle: String, folder: String) -> String {
            folder.isEmpty ? "\(bundle)/" : "\(bundle)/\(folder)/"
        }

        /// Where the executable finds those frameworks at run time: the folder above,
        /// relative to itself, as Xcode's app templates set `LD_RUNPATH_SEARCH_PATHS`.
        var frameworksRunpath: String {
            isShallow ? "@executable_path/Frameworks" : "@executable_path/../Frameworks"
        }
    }

    var layout: BundleLayout { BundleLayout(sdk: build.sdk) }

    /// The Swift nodes a target is built through. Named rather than imported: this
    /// package does not depend on SemelSwift, and a formula names a node by type name.
    static let swiftCompilerNamespace = derivedSettingNamespace(forTypeName: "SwiftCompiler")
    static let swiftLinkerNamespace   = derivedSettingNamespace(forTypeName: "SwiftLinker")

    /// The namespaces an Apple target's formula selects from, by what its targets hold: the
    /// clang tools only for a target with C-family sources, ibtool only for one with a xib or
    /// a storyboard, codesign only for a platform whose bundles are signed — the Mac's
    /// (B-77), lex only for a target with a lexer description and momc only for one with a
    /// Core Data model (B-77 item 4). `prepare` writes a block for each of these and of the
    /// package formulas' and no other, because a block nothing reads is reported as unused
    /// keys on every build.
    public static func configNamespaces(compilingCFamilySources: Bool, compilingInterfaceBuilderDocuments: Bool,
                                        signingBundles: Bool, generatingScanners: Bool,
                                        compilingDataModels: Bool, runningScripts: Bool = false,
                                        runningUITests: Bool = false) -> [String] {
        var namespaces = [
            AppleTargetEmitter.swiftCompilerNamespace,
            AppleTargetEmitter.swiftLinkerNamespace,
            AssetCatalogCompilerConfiguration.settingNamespace,
            StringCatalogCompilerConfiguration.settingNamespace,
        ]
        if compilingInterfaceBuilderDocuments {
            namespaces.append(IBToolCompilerConfiguration.settingNamespace)
        }
        if signingBundles {
            // A signed build is the one a release is: its dSYM and stripped executable too,
            // and its plists say what built them.
            namespaces += [CodeSignerConfiguration.settingNamespace, DSYMGeneratorConfiguration.settingNamespace,
                           SymbolStripperConfiguration.settingNamespace, BuildEnvironmentKeysConfiguration.settingNamespace]
        }
        if compilingCFamilySources {
            namespaces += [AppleTargetEmitter.clangPreprocessorNamespace, AppleTargetEmitter.clangCompilerNamespace]
        }
        if generatingScanners {
            namespaces.append(AppleTargetEmitter.lexGeneratorNamespace)
        }
        if compilingDataModels {
            namespaces.append(CoreDataModelCompilerConfiguration.settingNamespace)
        }
        if runningScripts {
            namespaces.append(ShellScriptPhaseConfiguration.settingNamespace)
        }
        // For the formula that asks for the tests, as a package's test blocks are written for
        // the line that asks for its tests (B-172).
        if runningUITests {
            namespaces.append(UITestRunnerAppConfiguration.settingNamespace)
        }
        return namespaces
    }

    /// Whether a build for `sdk` signs its bundles: the Mac's does, the simulator's does not.
    public static func signsBundles(forSDK sdk: String) -> Bool {
        AppleTargetEmitter.BundleLayout(sdk: sdk).isSigned
    }


    // MARK: - An application and what it embeds

    /// One application's build: the application, the extensions it embeds under its
    /// `PlugIns/`, the test bundles built with it, the command-line tools its copy-files
    /// phases put into it, and the frameworks other targets of the build make for it.
    public struct Application {
        public var application: AppleTarget
        public var extensions: [AppleTarget] = []
        /// Unit-test bundles the application hosts, each built into its `PlugIns/`.
        public var unitTests: [AppleTarget] = []
        /// UI-test bundles, each in a runner of its own.
        public var uiTests: [AppleTarget] = []
        /// Tools a copy-files phase copies, each with the folder of the bundle it lands in.
        var tools: [(target: AppleTarget, folder: String)] = []
        /// Dynamic frameworks other targets of the build make, each built once.
        var frameworks: [AppleTarget] = []

        public init(application: AppleTarget) {
            self.application = application
        }
    }

    /// The formula's blocks for `build`: its frameworks first, then each bundle. A
    /// simulator's bundles are the products they are made of, unsigned, as the simulator
    /// runs them, with the unit-test bundles under the application's `PlugIns/` and each
    /// UI-test bundle in its runner; a Mac's or a device's is one tree, signed once it is
    /// whole.
    public func applicationBlocks(_ build: Application) throws -> [String] {
        let application = build.application
        let extensions  = build.extensions
        let tests       = layout.isSigned ? [] : build.unitTests
        let uiTests     = self.build.sdk == "iphonesimulator" ? build.uiTests : []
        var blocks: [String] = []
        for framework in build.frameworks {
            blocks += try frameworkBlocks(for: framework)
        }
        let applicationBundle = application.productFileName

        guard layout.isSigned else {
            // Each bundle as the products it is made of, and what its run-script phases add
            // as a tree product over it (B-172).
            let bundles: [(target: AppleTarget, path: String)] = [(application, applicationBundle)]
                + extensions.map { ($0, layout.plugIn(in: applicationBundle, named: $0.productFileName)) }
            for bundleToBuild in bundles {
                let target = bundleToBuild.target
                let bundlePath = bundleToBuild.path
                var parts = try bundle(for: target, isTestHost: !tests.isEmpty && target.name == application.name)
                let identity = try TargetIdentity(target: target, settings: target.settings, sdk: self.build.sdk)
                let name = target.functionStem
                // What the scripts add joins the tree at the bundle's root — the resources' on
                // iOS — since two products of one name would be one of them.
                if let scripts = try scriptPhases(for: target, parts: parts, bundle: "bundle_\(name)().files", identity: identity) {
                    blocks.append(parts.tree(named: "bundle_\(name)"))
                    blocks += scripts.blocks
                    parts.parts = BundleParts.mergingTrees(parts.parts + [.tree(folder: "", inputs: "'scripts': \(scripts.added)")])
                }
                blocks += parts.products(in: bundlePath)
            }
            // Each unit-test bundle under the application's `PlugIns/`, where Xcode builds it
            // and XCTest finds it in a hosted run (B-172).
            let applicationName = application.functionStem
            let host = TestHost(compilerFunction: "compiler_\(applicationName)",
                                moduleName: try TargetIdentity(target: application, settings: application.settings,
                                                               sdk: self.build.sdk).moduleName,
                                executable: "executable_\(applicationName)().output",
                                packageProducts: application.packageProducts)
            for test in tests {
                let parts = try bundle(for: test, testHost: host)
                blocks += parts.products(in: layout.plugIn(in: applicationBundle, named: test.productFileName))
            }
            // Each UI-test bundle under its runner's `PlugIns/`, beside the runner's own files,
            // as Xcode lays `<Bundle>-Runner.app` out beside the application.
            for test in uiTests {
                let testSettings = test.settings
                let identity = try TargetIdentity(target: test, settings: testSettings, sdk: self.build.sdk)
                let runnerName = "\(identity.productName)-Runner"
                let runnerBundle = "\(runnerName).app"
                let name = test.functionStem
                let families = (testSettings["TARGETED_DEVICE_FAMILY"] ?? "1,2").split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ",")
                let literals = ["name": runnerName, "bundleIdentifier": "\(identity.bundleIdentifier).xctrunner", "deviceFamilies": families]
                blocks.append("func runner_\(name)() =\n    UITestRunnerApp(configuration: ['config': "
                              + "\(configuration(namespace: UITestRunnerAppConfiguration.settingNamespace, literals: literals))])")
                blocks.append("product \(Self.quoted("\(runnerBundle)/\(runnerName)")) = runner_\(name)().executable")
                blocks.append("product \(Self.quoted("\(runnerBundle)/\(layout.infoPlistPath)")) = runner_\(name)().infoPlist")
                blocks.append("product \(Self.quoted("\(runnerBundle)/\(layout.pkgInfoPath)")) = runner_\(name)().pkgInfo")
                let parts = try bundle(for: test)
                blocks += parts.products(in: layout.plugIn(in: runnerBundle, named: test.productFileName))
            }
            return blocks
        }

        // A Mac or device bundle is one tree, signed once it is whole: each extension is assembled
        // and signed with its own entitlements, then embedded under the app's `PlugIns/`,
        // and the app is signed over all of it, as Xcode signs what it has embedded.
        var plugIns: [BundleParts.Part] = []
        for anExtension in extensions {
            let parts = try bundle(for: anExtension)
            let signed = try signedBundle(parts, for: anExtension)
            blocks += signed.blocks
            plugIns.append(.tree(folder: layout.plugInPath(named: anExtension.productFileName),
                                 inputs: "\(Self.quoted(anExtension.productFileName)): \(signed.expression)"))
        }
        var parts = try bundle(for: application)
        parts.parts += plugIns
        // Each command-line tool of the build a copy-files phase puts into the bundle,
        // built and signed by itself, then copied where the phase says (B-77 item 4).
        for tool in build.tools {
            let signedTool = try signedTool(tool.target)
            blocks += signedTool.blocks
            parts.parts.append(.tree(folder: tool.folder, inputs: "\(Self.quoted(tool.target.productFileName)): \(signedTool.expression)"))
        }
        parts.parts = BundleParts.mergingTrees(parts.parts)
        let signed = try signedBundle(parts, for: application)
        blocks += signed.blocks
        blocks.append("product \(Self.quoted(applicationBundle + "/")) = \(signed.expression)")
        return blocks
    }

    // MARK: - Signing (B-77)

    /// The node a Mac bundle is signed by. Named rather than referenced, as the formula
    /// names every node.
    static let codeSignerNamespace = CodeSignerConfiguration.settingNamespace

    /// A bundle's parts as one tree, `bundle_<Target>()`, and that tree signed,
    /// `signed_<Target>()` — ad-hoc, with the entitlements `CODE_SIGN_ENTITLEMENTS` names,
    /// their `$(VAR)`s resolved over the target's settings as Xcode resolves them. The
    /// expression is what the bundle is once signed: the signer's tree, or the bundle's
    /// own when the target sets `CODE_SIGNING_ALLOWED = NO`.
    ///
    /// `ENABLE_HARDENED_RUNTIME = YES` signs with the hardened runtime, `-o runtime`, as
    /// Xcode does: NetNewsWire's Release app, and both its Mac extensions in either
    /// configuration.
    ///
    /// `CODE_SIGN_IDENTITY` is read and, when it names a certificate (`Apple Development`,
    /// NetNewsWire's `Mac Developer`), said in the formula and signed ad-hoc anyway: Semel
    /// signs with no certificate, and an ad-hoc signature is what lets the app run here.
    /// The setting a real identity would take is the signer's `identity`.
    ///
    /// The entitlements are the file's and, laid over them, what the target's sandbox and
    /// hardened-runtime settings stand for (`entitlements(fromSettings:)`).
    func signedBundle(_ parts: BundleParts, for target: AppleTarget) throws -> (blocks: [String], expression: String) {
        let settings = target.settings
        let name = target.functionStem
        let signed = settings["CODE_SIGNING_ALLOWED"] != "NO"
        let profile = signed ? provisioningProfile(for: target) : nil
        var parts = parts
        if let profile {
            parts.parts.append(.file(path: CodeSigner.embeddedProfile, expression: " \(profile)"))
        }
        var blocks = parts.blocks
        blocks.append(parts.tree(named: "bundle_\(name)"))
        // The run-script phases on the bundle, before it is signed (B-172).
        var bundle = "bundle_\(name)().files"
        let targetIdentity = try TargetIdentity(target: target, settings: settings, sdk: build.sdk)
        if let scripts = try scriptPhases(for: target, parts: parts, bundle: bundle, identity: targetIdentity) {
            blocks += scripts.blocks
            bundle = scripts.bundle
        }
        guard signed else {
            return (blocks, bundle)
        }

        var signer = ""
        let identity = settings["CODE_SIGN_IDENTITY"] ?? ""
        if !signsWithCertificate, !identity.isEmpty, identity != CodeSignerConfiguration.adHocIdentity {
            signer += "// CODE_SIGN_IDENTITY is \(Self.quoted(identity)): signed ad-hoc, as Semel signs with no certificate (B-77).\n"
        }
        // The hardened runtime is a fact about the bundle, as its entitlements are: a
        // literal, which a config file cannot turn off. A certificate is the machine's: its
        // SHA-1 is in the machine file, where prepare wrote it.
        var signerLiterals = signsWithCertificate ? [:] : ["identity": CodeSignerConfiguration.adHocIdentity]
        if settings["ENABLE_HARDENED_RUNTIME"] == "YES" {
            signerLiterals[CodeSignerConfiguration.hardenedRuntimeKey] = "true"
        }
        let signerConfiguration = configuration(namespace: Self.codeSignerNamespace, literals: signerLiterals)
        signer += "func signed_\(name)() =\n" +
                  "    CodeSigner(\n" +
                  "        configuration: ['config': \(signerConfiguration)],\n" +
                  "        bundle: [\(Self.quoted(target.productFileName)): \(bundle)]"
        let entitlementsFile = settings["CODE_SIGN_ENTITLEMENTS"].map(Self.projectRelativePath).flatMap { $0.isEmpty ? nil : $0 }
        var entitlementsFromSettings = Self.entitlements(fromSettings: settings)
        if profile != nil {
            entitlementsFromSettings.merge(Self.identifierEntitlements(settings: settings)) { _, identifier in identifier }
        }
        if entitlementsFile != nil || !entitlementsFromSettings.isEmpty {
            signer += ",\n        entitlements: ['entitlements': InfoPlistBuilder(\n"
            if !entitlementsFromSettings.isEmpty {
                signer += "            \(InfoPlistBuilder.keysProperty): '\(try Self.json(entitlementsFromSettings))',\n"
            }
            signer += "            \(InfoPlistBuilder.buildSettingsProperty): '\(parts.buildSettingsJSON)'"
            if let entitlementsFile {
                signer += ",\n            base: ['base': StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(entitlementsFile)"))).output]"
            }
            signer += "\n        ).plist]"
        }
        signer += "\n    )"
        blocks.append(signer)
        return (blocks, "signed_\(name)().files")
    }

    /// The entitlements a simulator build links into its executable (`SwiftLinker`'s
    /// `entitlements`), as an expression; nil for any other build, or a target with no
    /// entitlements file or that may not be signed. A simulator checks no signature: what
    /// the app may do — its Keychain groups, its App Groups — it reads from the
    /// executable's `__entitlements` section, which Xcode writes for every simulator build
    /// it signs "to run locally", with the team's prefix resolved and the
    /// `application-identifier` beside the file's keys. Without them an app's first
    /// Keychain read, in its own access group, fails and the app stops at launch.
    func simulatedEntitlements(identity: TargetIdentity, settings: XcodeBuildSettings, projectFolder: String,
                               targetName: String) throws -> String? {
        guard build.sdk.hasSuffix("simulator"), settings["CODE_SIGNING_ALLOWED"] != "NO",
              let file = settings["CODE_SIGN_ENTITLEMENTS"].map(Self.projectRelativePath), !file.isEmpty else {
            return nil
        }
        let keys = Self.identifierEntitlements(settings: settings).filter { $0.key == Self.applicationIdentifierEntitlement }
        let properties   = try Self.infoPlistProperties(identity: identity, settings: settings, targetName: targetName)
        let settingsJSON = properties[InfoPlistBuilder.buildSettingsProperty] ?? "{}"
        var expression = "InfoPlistBuilder(\n"
        if !keys.isEmpty {
            expression += "            \(InfoPlistBuilder.keysProperty): '\(try Self.json(keys))',\n"
        }
        expression += "            \(InfoPlistBuilder.buildSettingsProperty): '\(settingsJSON)',\n" +
                      "            base: ['base': StaticFile(path: \(Self.quoted("\(projectFolder)/\(file)"))).output]\n" +
                      "        ).plist"
        return expression
    }

    // MARK: - Run-script phases (B-172)

    /// The shells a phase may name that `/bin/sh -c` runs as the phase would: the system's
    /// `sh` is bash.
    static let scriptShells: Set<String> = ["/bin/sh", "/bin/bash"]

    /// The paths a script's text names below the project, `${SRCROOT}/App/…`.
    static let projectPathPattern = #"\$[{(]?(SRCROOT|PROJECT_DIR|SOURCE_ROOT)[})]?/[^"'\s;|&<>]+"#

    /// The target's run-script phases that run on its assembled bundle, as nodes: each a
    /// `ShellScriptPhase` given the bundle as the phases before it left it, the files it
    /// declares or names below the project, and the target's settings. Returned with the
    /// bundle once they have run and what they added, or nil for a target with none. A
    /// phase before the sources — one that generates them — or in another shell is said in a
    /// comment and not run.
    func scriptPhases(for target: AppleTarget, parts: BundleParts, bundle: String,
                      identity: TargetIdentity) throws -> (blocks: [String], bundle: String, added: String)? {
        let name = target.functionStem
        var blocks = target.scriptPhases.filter { !$0.runsOnTheBundle || !Self.scriptShells.contains($0.shellPath) }.map {
            "// Run-script phase \(Self.quoted($0.name)) is not run: "
                + ($0.runsOnTheBundle ? "its shell is \($0.shellPath)" : "it runs before the sources") + " (B-172)."
        }
        let phases = target.scriptPhases.filter { $0.runsOnTheBundle && Self.scriptShells.contains($0.shellPath) }
        guard !phases.isEmpty else {
            return nil
        }
        let projectFolder = target.projectFolder
        var environment = (try JSONSerialization.jsonObject(with: Data(parts.buildSettingsJSON.utf8)) as? [String: Any]) ?? [:]
        let resources = layout.isShallow ? target.productFileName : "\(target.productFileName)/Contents/Resources"
        let extras: [String: String] = [
            "SRCROOT": projectFolder, "PROJECT_DIR": projectFolder, "SOURCE_ROOT": projectFolder,
            "CONFIGURATION": build.configuration,
            "FULL_PRODUCT_NAME": target.productFileName, "WRAPPER_NAME": target.productFileName,
            "UNLOCALIZED_RESOURCES_FOLDER_PATH": resources,
            "CONTENTS_FOLDER_PATH": layout.isShallow ? target.productFileName : "\(target.productFileName)/Contents",
            "EXECUTABLE_PATH": "\(target.productFileName)/\(layout.executablePath(named: identity.productName))",
        ]
        environment.merge(extras) { _, extra in extra }
        let environmentJSON = try Self.json(environment)
        let configuration = configuration(namespace: ShellScriptPhaseConfiguration.settingNamespace, literals: [:])

        var current = bundle
        var added: [String] = []
        for (index, phase) in phases.enumerated() {
            // What the phase reads below the project: what it declares, and what its text names.
            var paths = Set(phase.inputPaths)
            let text = phase.script as NSString
            for match in try NSRegularExpression(pattern: Self.projectPathPattern)
                .matches(in: phase.script, range: NSRange(location: 0, length: text.length)) {
                paths.insert(text.substring(with: match.range))
            }
            let files = paths.sorted().map { path in
                ["$(SRCROOT)", "${SRCROOT}", "$SRCROOT", "$(PROJECT_DIR)", "${PROJECT_DIR}", "$PROJECT_DIR",
                 "$(SOURCE_ROOT)", "${SOURCE_ROOT}", "$SOURCE_ROOT"].reduce(path) { $0.replacingOccurrences(of: $1, with: projectFolder) }
            }.filter { $0.hasPrefix(projectFolder + "/") && !$0.contains("$") }.sorted()
            let fileWires = files.map { "            \(Self.quoted($0)): StaticFile(path: \(Self.quoted($0))).output" }
            let function = "script_\(name)_\(index)"
            blocks.append("// Run-script phase \(Self.quoted(phase.name)) (B-172).\n" +
                          "func \(function)() =\n" +
                          "    ShellScriptPhase(\n" +
                          "        script: '\(Data(phase.script.utf8).base64EncodedString())',\n" +
                          "        environment: '\(environmentJSON)',\n" +
                          "        configuration: ['config': \(configuration)],\n" +
                          "        bundle: [\(Self.quoted(target.productFileName)): \(current)]" +
                          Self.wires("files", fileWires) +
                          "\n    )")
            added.append("'\(index)': \(function)().added")
            current = "TreeMerger(input: ['bundle': \(current), 'script': \(function)().added]).files"
        }
        return (blocks, current, "TreeMerger(input: [\(added.joined(separator: ", "))]).files")
    }

    /// The entitlement naming the app to the system: its team's prefix and bundle identifier.
    static let applicationIdentifierEntitlement = "application-identifier"
    /// The entitlement naming the team a device build is signed for.
    static let teamIdentifierEntitlement = "com.apple.developer.team-identifier"

    /// The entitlements that name the app and its team, which Xcode adds to the target's
    /// own when it signs for a team: `application-identifier`, the team's prefix and the
    /// bundle identifier, and the team on its own. Each left out when what it is made of
    /// is not set.
    static func identifierEntitlements(settings: XcodeBuildSettings) -> [String: Any] {
        var keys: [String: Any] = [:]
        if let prefix = settings["AppIdentifierPrefix"], !prefix.isEmpty,
           let bundleIdentifier = settings["PRODUCT_BUNDLE_IDENTIFIER"], !bundleIdentifier.isEmpty {
            keys[applicationIdentifierEntitlement] = prefix + bundleIdentifier
        }
        if let team = settings["DEVELOPMENT_TEAM"], !team.isEmpty {
            keys[teamIdentifierEntitlement] = team
        }
        return keys
    }

    /// Whether the build is signed with a certificate and a provisioning profile, as one
    /// for an iOS device is, rather than ad-hoc (B-172).
    var signsWithCertificate: Bool { build.sdk == "iphoneos" }

    /// The provisioning profile a device build of `target` embeds, as an expression: the
    /// one `semel-swift prepare --platform ios` chose for its bundle identifier and copied
    /// into the root's `Dependencies` (`ProvisioningProfiles`). Nil for any other build,
    /// and for a target that is not an application or an extension.
    func provisioningProfile(for target: AppleTarget) -> String? {
        let settings = target.settings
        let productExtension = (target.productFileName as NSString).pathExtension
        guard signsWithCertificate, ["app", "appex"].contains(productExtension),
              let bundleIdentifier = settings["PRODUCT_BUNDLE_IDENTIFIER"], !bundleIdentifier.isEmpty else {
            return nil
        }
        let path = "\(build.root)/\(ProvisioningProfiles.path(forBundleIdentifier: bundleIdentifier))"
        return "StaticFile(path: \(Self.quoted(path))).output"
    }

    /// A command-line tool's executable, linked as a target's is, and signed by itself with
    /// its own entitlements and hardened runtime: Sequel Ace's `SequelAceTunnelAssistant`,
    /// which the app's phase copies beside its executable and Xcode signs on copy
    /// (`CodeSignOnCopy`). A tool has no bundle, so it is its executable alone, a tree of
    /// one file named as the tool, which `CodeSigner` signs as the file it is. Its
    /// Info.plist is not part of it: Xcode embeds one in a tool's binary only when
    /// `CREATE_INFOPLIST_SECTION_IN_BINARY` says so, which Sequel Ace's does not.
    func signedTool(_ tool: AppleTarget) throws -> (blocks: [String], expression: String) {
        let identity = try TargetIdentity(target: tool, settings: tool.settings, sdk: build.sdk)
        let parts = try bundle(for: tool)
        let executablePath = layout.executablePath(named: identity.productName)
        guard let executable = parts.parts.first(where: { if case .file(executablePath, _) = $0 { return true } else { return false } }),
              case .file(_, let expression) = executable else {
            throw XcodeProjectError.targetHasNoSources(tool.name)
        }
        let toolParts = BundleParts(blocks: parts.blocks, parts: [.file(path: tool.productFileName, expression: expression)],
                                    buildSettingsJSON: parts.buildSettingsJSON)
        return try signedBundle(toolParts, for: tool)
    }

    /// The Boolean settings Xcode's Signing & Capabilities editor writes for the sandbox
    /// and the hardened runtime (`CoreBuildSystem.xcspec`, "App Sandbox & Hardened
    /// Runtime"), each with the entitlement Xcode signs with when it is `YES`.
    static let entitlementFlags: [String: String] = [
        "ENABLE_APP_SANDBOX": "com.apple.security.app-sandbox",
        "AUTOMATION_APPLE_EVENTS": "com.apple.security.automation.apple-events",
        "RUNTIME_EXCEPTION_ALLOW_DYLD_ENVIRONMENT_VARIABLES": "com.apple.security.cs.allow-dyld-environment-variables",
        "RUNTIME_EXCEPTION_ALLOW_JIT": "com.apple.security.cs.allow-jit",
        "RUNTIME_EXCEPTION_ALLOW_UNSIGNED_EXECUTABLE_MEMORY": "com.apple.security.cs.allow-unsigned-executable-memory",
        "RUNTIME_EXCEPTION_DEBUGGING_TOOL": "com.apple.security.cs.debugger",
        "RUNTIME_EXCEPTION_DISABLE_EXECUTABLE_PAGE_PROTECTION": "com.apple.security.cs.disable-executable-page-protection",
        "RUNTIME_EXCEPTION_DISABLE_LIBRARY_VALIDATION": "com.apple.security.cs.disable-library-validation",
        "ENABLE_INCOMING_NETWORK_CONNECTIONS": "com.apple.security.network.server",
        "ENABLE_OUTGOING_NETWORK_CONNECTIONS": "com.apple.security.network.client",
        "ENABLE_RESOURCE_ACCESS_CAMERA": "com.apple.security.device.camera",
        "ENABLE_RESOURCE_ACCESS_AUDIO_INPUT": "com.apple.security.device.audio-input",
        "ENABLE_RESOURCE_ACCESS_USB": "com.apple.security.device.usb",
        "ENABLE_RESOURCE_ACCESS_PHOTO_LIBRARY": "com.apple.security.personal-information.photos-library",
        "ENABLE_RESOURCE_ACCESS_PRINTING": "com.apple.security.print",
        "ENABLE_RESOURCE_ACCESS_BLUETOOTH": "com.apple.security.device.bluetooth",
        "ENABLE_RESOURCE_ACCESS_CONTACTS": "com.apple.security.personal-information.addressbook",
        "ENABLE_RESOURCE_ACCESS_LOCATION": "com.apple.security.personal-information.location",
        "ENABLE_RESOURCE_ACCESS_CALENDARS": "com.apple.security.personal-information.calendars",
    ]

    /// The ones that take `readonly` or `readwrite`, each the entitlement's stem, which the
    /// value completes: `ENABLE_USER_SELECTED_FILES = readwrite` is
    /// `com.apple.security.files.user-selected.read-write`.
    static let entitlementAccessLevels: [String: String] = [
        "ENABLE_USER_SELECTED_FILES": "com.apple.security.files.user-selected",
        "ENABLE_FILE_ACCESS_DOWNLOADS_FOLDER": "com.apple.security.files.downloads",
        "ENABLE_FILE_ACCESS_PICTURE_FOLDER": "com.apple.security.assets.pictures",
        "ENABLE_FILE_ACCESS_MUSIC_FOLDER": "com.apple.security.assets.music",
        "ENABLE_FILE_ACCESS_MOVIES_FOLDER": "com.apple.security.assets.movies",
    ]

    /// What a target's sandbox and hardened-runtime settings add to its entitlements, as
    /// Xcode adds them when it signs: CodeEdit's `RUNTIME_EXCEPTION_DISABLE_LIBRARY_VALIDATION
    /// = YES` is the entitlement that lets its app, signed with the hardened runtime, load
    /// Sparkle, whose signature is not its own (B-77). Without it the process is killed at
    /// launch: `Library not loaded … different Team IDs`.
    static func entitlements(fromSettings settings: XcodeBuildSettings) -> [String: Any] {
        var entitlements: [String: Any] = [:]
        for (setting, entitlement) in entitlementFlags.sorted(by: { $0.key < $1.key }) where settings[setting] == "YES" {
            entitlements[entitlement] = true
        }
        for (setting, stem) in entitlementAccessLevels.sorted(by: { $0.key < $1.key }) {
            switch settings[setting] {
            case "readonly":  entitlements["\(stem).read-only"] = true
            case "readwrite": entitlements["\(stem).read-write"] = true
            default:          break
            }
        }
        return entitlements
    }


    // MARK: - One target's bundle

    /// What one target's bundle is made of: the funcs its parts are built through, and
    /// each part at its place in the bundle. Where the bundle is does not enter into it —
    /// `products(in:)` names the parts as products under a path, `tree(named:)` assembles
    /// them into one tree to be signed.
    struct BundleParts {
        enum Part {
            /// A file at its path in the bundle, and what gives it, as written after a
            /// product's `=`: on the same line (` StaticFile(…).output`) or on the next.
            case file(path: String, expression: String)
            /// Trees merged under a folder of the bundle — `""` for its root — as the
            /// text of the merger's `input:` list.
            case tree(folder: String, inputs: String)
        }

        var blocks: [String] = []
        var parts: [Part] = []
        /// The target's evaluated settings as JSON, the variables its Info.plist and its
        /// entitlements may name.
        var buildSettingsJSON = "{}"

        /// The parts with every tree for one folder merged into the first: a folder a
        /// copy-files phase copies into `Contents/Resources` joins the resources' tree, where
        /// two trees under one folder would be two products of one name.
        static func mergingTrees(_ parts: [Part]) -> [Part] {
            var merged: [Part] = []
            for part in parts {
                guard case .tree(let folder, let inputs) = part,
                      let index = merged.firstIndex(where: { if case .tree(folder, _) = $0 { return true } else { return false } }),
                      case .tree(_, let earlier) = merged[index] else {
                    merged.append(part)
                    continue
                }
                merged[index] = .tree(folder: folder, inputs: earlier + ", " + inputs)
            }
            return merged
        }

        /// The funcs, then each part a product of its own under `bundle`: the bundle as
        /// it is exported, unsigned.
        func products(in bundle: String) -> [String] {
            blocks + parts.map { part in
                switch part {
                case .file(let path, let expression):
                    return "product \(AppleTargetEmitter.quoted("\(bundle)/\(path)")) =\(expression)"
                case .tree(let folder, let inputs):
                    return "product \(AppleTargetEmitter.quoted(BundleLayout.treeProduct(in: bundle, folder: folder))) = "
                         + "TreeMerger(input: [\(inputs)]).files"
                }
            }
        }

        /// The parts as one tree, `func <name>() = TreeMerger(…).files`: the files in a
        /// `TreeBuilder`, each keeping the mode its source gives it, and each tree merged
        /// under its folder.
        func tree(named name: String) -> String {
            var files: [String] = []
            var trees: [String] = []
            for part in parts {
                switch part {
                case .file(let path, let expression):
                    let expression = expression.drop { $0 == " " || $0 == "\n" }.replacingOccurrences(of: "\n", with: "\n    ")
                    files.append("        \(AppleTargetEmitter.quoted(path)): \(expression)")
                case .tree(let folder, let inputs):
                    let under = folder.isEmpty ? "" : "under: \(AppleTargetEmitter.quoted(folder)), "
                    trees.append("    \(AppleTargetEmitter.quoted(folder.isEmpty ? "root" : folder)): TreeMerger(\(under)input: [\(inputs)]).files")
                }
            }
            let fileTree = files.isEmpty ? [] : ["    'files': TreeBuilder(input: [\n" + files.joined(separator: ",\n") + "\n    ]).files"]
            return "func \(name)() = TreeMerger(input: [\n" + (fileTree + trees).joined(separator: ",\n") + "\n]).files"
        }
    }

    // MARK: - The Swift compile

    /// The literals every Swift compile of `target` takes: its module and triple, what its
    /// folders leave out, its language mode, its own Swift settings — its conditions, the
    /// features and checking its language settings choose, warnings as errors,
    /// `OTHER_SWIFT_FLAGS` — as the literals a package target's `swiftSettings` become
    /// (facts about the target a config file must not change), and the configuration's code
    /// generation.
    func swiftCompilerLiterals(of target: AppleTarget, identity: TargetIdentity) throws -> [String: String] {
        var literals = ["moduleName": identity.moduleName,
                        "target": identity.target]
        if !target.excludedPaths.isEmpty {
            literals["excludedPaths"] = target.excludedPaths.joined(separator: ",")
        }
        if let languageMode = identity.languageMode {
            literals["languageMode"] = languageMode
        }
        literals.merge(try XcodeSwiftSettings(settings: target.settings, languageMode: identity.languageMode).literals()) { _, swift in swift }
        literals.merge(Self.swiftCodeGeneration(target.settings)) { _, configuration in configuration }
        return literals
    }

    /// `compiler_<stem>()`: the target's folders on `inputFolder` — the compiler walks each —
    /// its other sources one by one, and what it compiles against.
    func swiftCompilerBlock(of target: AppleTarget, literals: [String: String], sources: [String],
                            moduleTrees: [String], frameworkTrees: [String], bridgingWires: String = "") -> String {
        let folderWires = target.sourceFolders.enumerated().map { index, folder in
            "        'folder\(index)': Folder(path: '\(folder)').manifest"
        }
        return "func compiler_\(target.functionStem)() =\n" +
               "    SwiftCompiler(\n" +
               "        configuration: ['config': \(configuration(namespace: Self.swiftCompilerNamespace, literals: literals))]" +
               (folderWires.isEmpty ? "" : ",\n        inputFolder: [\n" + folderWires.joined(separator: ",\n") + "\n        ]") +
               (sources.isEmpty ? "" : ",\n        extraSourceFiles: [\n" + sources.joined(separator: ",\n") + "\n        ]") +
               (moduleTrees.isEmpty ? "" : ",\n        moduleTrees: [\n" + moduleTrees.joined(separator: ",\n") + "\n        ]") +
               Self.wires("frameworkTrees", frameworkTrees) +
               bridgingWires +
               "\n    )"
    }

    /// A Swift source on `extraSourceFiles`, by the key the compiler places it at.
    static func sourceWire(_ file: AppleTarget.File) -> String {
        "        \(quoted(file.key)): StaticFile(path: \(quoted(file.path))).output"
    }

    /// The module a static dependency's compile writes, as the tree a compile takes on
    /// `moduleTrees`: `GreetingKit.swiftmodule`, under the module's name.
    static func staticModuleTree(_ dependency: AppleTarget.StaticDependency) -> String {
        "        \(quoted(dependency.moduleName)): TreeBuilder(input: [\(quoted("\(dependency.moduleName).swiftmodule")): "
            + "compiler_\(dependency.functionStem)().swiftmodule]).files"
    }

    /// A static dependency's objects, as a link takes them on `objectTrees`.
    static func staticObjectTree(_ dependency: AppleTarget.StaticDependency) -> String {
        "        \(quoted("\(dependency.moduleName) objects")): compiler_\(dependency.functionStem)().objects"
    }

    // MARK: - A static framework or library (decision 5)

    /// A static framework's or library's build: its Swift compiled into the module its
    /// importers compile against and the objects the application or test bundle that links
    /// it takes in, as Xcode links a static target into the first non-static target above it.
    /// Its archive is no product: Xcode's products folder holds one, but nothing a person
    /// runs or ships does, and a product nothing needs is a build nothing asked for.
    public func staticLibraryBlocks(for target: AppleTarget) throws -> [String] {
        let identity = try TargetIdentity(target: target, settings: target.settings, sdk: build.sdk)
        let moduleTrees = target.packageProducts.sorted().map {
            "        '\($0)': \(FormulaIdentifier.modulesFunc(forProduct: $0))().files"
        } + target.staticDependencies.map(Self.staticModuleTree)
        let frameworkTrees = target.packageProducts.sorted().map {
            "        '\($0)': \(FormulaIdentifier.frameworksFunc(forProduct: $0))().files"
        }
        return [swiftCompilerBlock(of: target, literals: try swiftCompilerLiterals(of: target, identity: identity),
                                   sources: target.swiftSources.map(Self.sourceWire), moduleTrees: moduleTrees,
                                   frameworkTrees: frameworkTrees)]
    }

    // MARK: - One target's bundle

    /// One target's bundle: `Ice Cubes.app`, or `Share.appex`, which the app embeds under
    /// its `PlugIns/`.
    ///
    /// `isTestHost`: the application unit-test bundles are built against, whose module is
    /// written and whose executable is a func they link against. `testHost`: the bundle is a
    /// unit-test bundle that application hosts (B-172).
    func bundle(for target: AppleTarget, isTestHost: Bool = false, testHost: TestHost? = nil) throws -> BundleParts {
        let settings = target.settings
        let identity = try TargetIdentity(target: target, settings: settings, sdk: build.sdk)
        let name = target.functionStem
        var blocks: [String] = []
        var bundleTrees: [String] = []
        var products: [BundleParts.Part] = []
        let packageProducts = target.packageProducts

        // ── sources ──────────────────────────────────────────────────────────
        // A test bundle compiles against its host's module and so against every module that
        // one was compiled against: the host's package products' too, each once.
        let compiledProducts = (packageProducts + (testHost?.packageProducts ?? [])).sorted()
            .reduce(into: [String]()) { unique, product in
                if unique.last != product {
                    unique.append(product)
                }
            }
        var moduleTrees = compiledProducts.map {
            "        '\($0)': \(FormulaIdentifier.modulesFunc(forProduct: $0))().files"
        }
        if let testHost {
            moduleTrees.append("        \(Self.quoted("\(testHost.moduleName) module")): TreeBuilder(input: ["
                               + "\(Self.quoted("\(testHost.moduleName).swiftmodule")): \(testHost.compilerFunction)().swiftmodule]).files")
        }
        moduleTrees += target.staticDependencies.map(Self.staticModuleTree)
        let objectTrees = packageProducts.sorted().map {
            "        '\($0)': \(FormulaIdentifier.objectsFunc(forProduct: $0))().files"
        }
        // What each product's objects need from the linker — its targets' frameworks and
        // libraries, the C++ runtime — which the linker takes the union of (B-55).
        var linkRequirements = packageProducts.sorted().map {
            "        '\($0)': \(FormulaIdentifier.linkRequirementsFunc(forProduct: $0))().output"
        }
        // Each product's binary targets' frameworks, which the target compiles and links
        // against (B-77), and the dynamic ones among them, which the bundle embeds — a static
        // framework is linked in and loaded from nowhere (B-77 item 12); both empty for a
        // product that reaches none.
        let frameworkTrees = packageProducts.sorted().map {
            "        '\($0)': \(FormulaIdentifier.frameworksFunc(forProduct: $0))().files"
        }
        // What the host's module was compiled against, which a test bundle compiles against and
        // does not link: the host has those in it, and the bundle is loaded into the host.
        let hostFrameworkTrees = Set(testHost?.packageProducts ?? []).subtracting(packageProducts).sorted().map {
            "        '\($0)': \(FormulaIdentifier.frameworksFunc(forProduct: $0))().files"
        }
        let embeddedFrameworkTrees = packageProducts.sorted().map {
            "        '\($0)': \(FormulaIdentifier.embeddedFrameworksFunc(forProduct: $0))().files"
        }
        var compilerLiterals = try swiftCompilerLiterals(of: target, identity: identity)
        var compilerArguments: [String] = []
        if target.isExtension {
            compilerArguments.append("-application-extension")
        }
        // A test bundle's `@testable import` reads the host's internal declarations, which the
        // host's module carries only when compiled with testing enabled, as Xcode's Debug
        // configuration compiles it.
        if isTestHost && settings["ENABLE_TESTABILITY"] == "YES" {
            compilerArguments.append("-enable-testing")
        }
        // A test bundle of either kind imports XCTest, and links it.
        let isTestBundle = testHost != nil || target.isUITestBundle
        if isTestBundle {
            compilerLiterals["findsTestingModules"] = "true"
        }
        let objectiveC = target.objectiveC
        // The importer parses the bridging header as the target's C-family sources are
        // preprocessed, so it is told the same macros, as Xcode tells it.
        if objectiveC.bridgingHeader != nil {
            for definition in objectiveC.defines {
                compilerArguments += ["-Xcc", "-D\(definition)"]
            }
        }
        if !compilerArguments.isEmpty {
            compilerLiterals["arguments"] = compilerArguments.joined(separator: ",")
        }
        // The Objective-C interface of the target's Swift, which its Objective-C imports by
        // the name the settings give it — Xcode's default is `<Module>-Swift.h` — and which
        // the compiler writes only when there is Objective-C to import it (B-77 item 4).
        let objectiveCHeaderName = !objectiveC.hasSources ? nil
            : (settings["SWIFT_OBJC_INTERFACE_HEADER_NAME"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(identity.moduleName)-Swift.h")
        if let objectiveCHeaderName {
            compilerLiterals["objectiveCHeaderName"] = objectiveCHeaderName
        }
        // Nothing imports an application's or an extension's module, and writing it is a
        // type-check of the whole module on one core, which an edit to one file paid in full
        // (B-172). The Objective-C interface needs it, and so do the test bundles a host's
        // is imported by.
        if objectiveCHeaderName == nil && !isTestHost {
            compilerLiterals["emitsModule"] = "false"
        }
        var sources = target.swiftSources.map(Self.sourceWire)
        // The target's headers as one tree, by their paths relative to the project's folder:
        // what its bridging header imports from — the shape a package's C target hands a
        // Swift importer, `headers_<Target>()` — and its C-family sources' header map.
        let headerTree = objectiveC.headers
        let hasHeaderTree = !headerTree.isEmpty && (objectiveC.bridgingHeader != nil || objectiveC.hasSources)
        if hasHeaderTree {
            blocks.append(Self.treeBuilder(named: "headers_\(name)", files: headerTree))
        }
        // The bridging header by itself, and the tree beside it.
        var bridgingWires = ""
        if let bridgingHeader = objectiveC.bridgingHeader {
            bridgingWires += ",\n        bridgingHeader: [\(Self.quoted(bridgingHeader)): "
                           + "StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(bridgingHeader)"))).output]"
            if hasHeaderTree {
                bridgingWires += ",\n        headerTrees: [\(Self.quoted(target.name)): headers_\(name)().files]"
            }
        }

        // ── frameworks that are neither the SDK's nor a package's (B-77 item 4) ──
        // A prebuilt framework of the project's tree the target links travels as the tree it
        // is, links kept: compiled against, linked by name, and embedded where a copy-files
        // phase puts it. One a framework search path finds without the phase naming it is
        // compiled against and nothing more. A framework another target builds is the tree
        // that target makes, compiled against, linked and embedded the same way.
        let frameworks = target.frameworks
        var compiledFrameworkTrees: [String] = []
        if !frameworks.linked.isEmpty {
            blocks.append(Self.frameworkMerger(named: "linkedFrameworks_\(name)", frameworks: frameworks.linked,
                                               projectFolder: target.projectFolder))
            compiledFrameworkTrees.append("        \(Self.quoted("\(target.name) linked")): linkedFrameworks_\(name)().files")
        }
        if !frameworks.searched.isEmpty {
            blocks.append(Self.frameworkMerger(named: "searchedFrameworks_\(name)", frameworks: frameworks.searched,
                                               projectFolder: target.projectFolder))
            compiledFrameworkTrees.append("        \(Self.quoted("\(target.name) searched")): searchedFrameworks_\(name)().files")
        }
        let builtFrameworkTrees = frameworks.built.map {
            "        \(Self.quoted($0)): \(Self.frameworkFunction(for: $0))().files"
        }
        compiledFrameworkTrees += builtFrameworkTrees
        // A framework another target builds that this one depends on and does not link is
        // compiled against all the same, as Xcode finds it in the products folder: the
        // tunnel assistant's `#import <SPMySQL/SPMySQL.h>` (B-77 item 4).
        compiledFrameworkTrees += frameworks.builtCompiledAgainst.map {
            "        \(Self.quoted($0)): \(Self.frameworkFunction(for: $0))().files"
        }
        blocks += target.notes.map { "// \($0)" }

        // ── asset catalogs ───────────────────────────────────────────────────
        let resources = target.resources
        var partials: [String] = []
        if !resources.catalogs.isEmpty {
            var assetLiterals = ["platform": build.sdk,
                                 "minimumDeploymentTarget": identity.deploymentTarget,
                                 "targetDevices": identity.targetDevices]
            if let appIcon = settings["ASSETCATALOG_COMPILER_APPICON_NAME"] {
                assetLiterals["appIcon"] = appIcon
            }
            // The colors the partial Info.plist names, as Xcode passes them to actool.
            if let accentColor = settings["ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME"], !accentColor.isEmpty {
                assetLiterals["accentColor"] = accentColor
            }
            if let widgetBackground = settings["ASSETCATALOG_COMPILER_WIDGET_BACKGROUND_COLOR_NAME"], !widgetBackground.isEmpty {
                assetLiterals["widgetBackgroundColor"] = widgetBackground
            }
            let symbols = AssetSymbolSettings(settings: settings, bundleIdentifier: identity.bundleIdentifier)
            if let symbols {
                assetLiterals.merge(symbols.literals) { _, symbol in symbol }
            }
            let catalogWires = Array(Set(resources.catalogs)).sorted().map { "        '\(($0 as NSString).lastPathComponent)': Folder(path: '\($0)').manifest" }
            blocks.append(
                "func assets_\(name)() =\n" +
                "    AssetCatalogCompiler(\n" +
                "        configuration: ['config': \(configuration(namespace: AssetCatalogCompilerConfiguration.settingNamespace, literals: assetLiterals))],\n" +
                "        catalogs: [\n" + catalogWires.joined(separator: ",\n") + "\n        ]\n" +
                "    )")
            bundleTrees.append("'assets': assets_\(name)().files")
            partials.append("'assets': assets_\(name)().partialInfoPlist")
            // The Swift actool writes for the catalogs' colors and images, compiled with the
            // target's sources as Xcode compiles its `GeneratedAssetSymbols.swift` (B-77
            // item 10): `Color.amber`, `ImageResource.gitHubIcon`.
            if symbols != nil {
                sources.append("        \(Self.quoted(AssetCatalogCompiler.swiftAssetSymbolsFile)): "
                               + "assets_\(name)().\(AssetCatalogCompiler.swiftAssetSymbols)")
            }
        }

        blocks.append(swiftCompilerBlock(of: target, literals: compilerLiterals, sources: sources, moduleTrees: moduleTrees,
                                         frameworkTrees: frameworkTrees + hostFrameworkTrees + compiledFrameworkTrees,
                                         bridgingWires: bridgingWires))

        // The target's C-family sources, each preprocessed and compiled by itself as a
        // package's C target's are, over the target's folders as header folders — what
        // Xcode's header map lets a quoted import find — and linked into the executable.
        // The Swift objects are a tree, on `objectTrees`: one object, or one per file from a
        // batch compile (B-172).
        var objectEntries: [String] = []
        if objectiveC.hasSources {
            // What each preprocess is given besides its source: the header folders, the
            // header map — the target's headers on `-iquote`, and by name under its product
            // — the prefix header, and the frameworks (B-77 item 4).
            var headerWires = Self.wires("headerFolders", objectiveC.headerFolders.map {
                "            \(Self.quoted($0)): Folder(path: \(Self.quoted($0))).manifest"
            })
            if hasHeaderTree {
                headerWires += ",\n        quoteHeaderTrees: [\(Self.quoted(target.projectFolder)): headers_\(name)().files]"
            }
            if let objectiveCHeaderName {
                headerWires += ",\n        headerTrees: [" + Self.generatedHeaders(objectiveCHeaderName, product: identity.productName,
                                                                               compiler: "compiler_\(name)") + "]"
            }
            if let prefixHeader = objectiveC.prefixHeader {
                headerWires += ",\n        prefixHeader: [\(Self.quoted(prefixHeader)): StaticFile(path: \(Self.quoted(prefixHeader))).output]"
            }
            headerWires += Self.wires("frameworkTrees", compiledFrameworkTrees + frameworkTrees)
            // The package products' modules: `@import FMDB;` in Sequel Ace's Objective-C.
            headerWires += Self.wires("moduleTrees", moduleTrees)
            if !objectiveC.searchPathsOutside.isEmpty {
                blocks.append("// Search paths and a prefix header outside the project, which no push can fill, are left out (B-77 item 4): "
                              + objectiveC.searchPathsOutside.joined(separator: ", "))
            }
            // A source a node of the build writes — a lex scanner — is preprocessed from that
            // node's output, keyed by the path Xcode would give it beside its description.
            func preprocessor(named function: String, literals: [String: String], generated: Bool = false) -> String {
                "func \(function)(path\(generated ? ", source" : "")) =\n" +
                "    ClangPreprocessor(\n" +
                "        configuration: ['config': \(configuration(namespace: Self.clangPreprocessorNamespace, literals: literals))],\n" +
                "        input: [path: \(generated ? "source" : "StaticFile(path: path)")]" +
                headerWires +
                "\n    )"
            }
            blocks.append(preprocessor(named: "preprocess_\(name)", literals: objectiveC.preprocessorLiterals))
            let compilerConfiguration = configuration(namespace: Self.clangCompilerNamespace, literals: objectiveC.compilerLiterals)
            // What the preprocessed text imports, the compile loads again: from the frameworks'
            // and the packages' trees, or with `explicitModules` from the `.pcm` files alone,
            // which leaves the trees out of its sandbox and its key.
            let compilerFrameworks = build.explicitModules ? [] : compiledFrameworkTrees + frameworkTrees
            let compilerModules = build.explicitModules ? [] : moduleTrees
            let compilerFrameworkWires = (compilerFrameworks.isEmpty ? ""
                : ", frameworkTrees: [" + compilerFrameworks.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ") + "]")
                + (compilerModules.isEmpty ? ""
                : ", moduleTrees: [" + compilerModules.map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ") + "]")
            // A source with flags of its own (`additionalCompilerFlagsByRelativePath`) is
            // preprocessed and compiled by nodes of its own, the flags after the target's,
            // as Xcode passes them after `OTHER_CFLAGS`.
            var flaggedIndex = 0
            for source in objectiveC.sources {
                var preprocessorFunction = "preprocess_\(name)"
                var sourceCompilerConfiguration = compilerConfiguration
                if let fileFlags = objectiveC.fileFlags[source] {
                    preprocessorFunction = "preprocess_\(name)_\(flaggedIndex)"
                    flaggedIndex += 1
                    blocks.append(preprocessor(named: preprocessorFunction,
                                               literals: objectiveC.preprocessorLiterals(adding: fileFlags)))
                    sourceCompilerConfiguration = configuration(namespace: Self.clangCompilerNamespace,
                                                                literals: objectiveC.compilerLiterals(adding: fileFlags))
                }
                let preprocessed = "\(preprocessorFunction)(path: \(Self.quoted(source)))"
                objectEntries.append("\(Self.quoted(source + ".o")): ClangCompiler(configuration: ['config': \(sourceCompilerConfiguration)], "
                                     + "input: [\(Self.quoted(source + ".p")): \(preprocessed)]"
                                     + "\(compilerFrameworkWires)\(Self.precompiledModulesWire(preprocessed))).output")
            }
            // Each lexer description run through lex, `LEXFLAGS` its arguments, and the scanner
            // it writes built with the target's settings as Xcode builds it (B-77 item 4).
            if !objectiveC.generatedSources.isEmpty {
                blocks.append(preprocessor(named: "preprocessGenerated_\(name)", literals: objectiveC.preprocessorLiterals,
                                           generated: true))
                let lexFlags = settings.list("LEXFLAGS")
                let lexConfiguration = configuration(namespace: Self.lexGeneratorNamespace,
                                                     literals: lexFlags.isEmpty ? [:] : ["arguments": lexFlags.joined(separator: ",")])
                for (index, generated) in objectiveC.generatedSources.enumerated() {
                    blocks.append(
                        "func lex_\(name)_\(index)() =\n" +
                        "    LexGenerator(\n" +
                        "        configuration: ['config': \(lexConfiguration)],\n" +
                        "        input: [\(Self.quoted(generated.description)): StaticFile(path: \(Self.quoted(generated.description))).output]\n" +
                        "    )")
                    let preprocessed = "preprocessGenerated_\(name)(path: \(Self.quoted(generated.path)), source: lex_\(name)_\(index)().output)"
                    objectEntries.append("\(Self.quoted(generated.path + ".o")): ClangCompiler(configuration: ['config': \(compilerConfiguration)], "
                                         + "input: [\(Self.quoted(generated.path + ".p")): \(preprocessed)]"
                                         + "\(compilerFrameworkWires)\(Self.precompiledModulesWire(preprocessed))).output")
                }
            }
        }

        // ── the executable ───────────────────────────────────────────────────
        var linkerArguments: [String] = target.sdkFrameworks.sorted().flatMap { ["-framework", $0] }
        linkerArguments += target.weakSDKFrameworks.sorted().flatMap { ["-weak_framework", $0] }
        // The SDK's libraries, `-lz` for `libz.tbd` (B-77 item 4).
        linkerArguments += target.sdkLibraries.map { "-l\($0)" }
        if target.isExtension {
            // What ld needs for an app extension, through the swiftc driver: its entry
            // point, and the flag that marks it safe for one.
            linkerArguments += ["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain", "-Xlinker", "-application_extension"]
        }
        // Code nothing reaches left out, as Xcode links where `DEAD_CODE_STRIPPING` says so —
        // but for a test host, whose test bundles resolve what they call in it when loaded.
        if settings["DEAD_CODE_STRIPPING"] == "YES" && !isTestHost {
            linkerArguments += ["-Xlinker", "-dead_strip"]
        }
        var linkerLiterals = ["linkage": "executable", "outputName": identity.productName, "target": identity.target]
        // A test bundle is a loadable bundle linked with XCTest, and a unit-test bundle against
        // its host's executable, which it is loaded into; it finds the frameworks of the app it
        // is in, or its own.
        if isTestBundle {
            linkerLiterals["linkage"] = "bundle"
            linkerLiterals["findsTestingModules"] = "true"
            linkerArguments += ["-framework", "XCTest",
                                "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
                                "-Xlinker", "-rpath", "-Xlinker", "@loader_path/Frameworks"]
        }
        if !linkerArguments.isEmpty {
            linkerLiterals["arguments"] = linkerArguments.joined(separator: ",")
        }
        // A library in the project's tree is linked by its file, where the phase names it.
        for library in target.libraryFiles {
            objectEntries.append("\(Self.quoted(library)): StaticFile(path: \(Self.quoted("\(target.projectFolder)/\(library)"))).output")
        }
        let linkedFrameworkTrees = frameworkTrees
            + (frameworks.linked.isEmpty ? [] : ["        \(Self.quoted("\(target.name) linked")): linkedFrameworks_\(name)().files"])
            + builtFrameworkTrees
        // Passed as an `-rpath` only when the frameworks trees hold a framework.
        if !linkedFrameworkTrees.isEmpty {
            linkerLiterals["frameworksRunpath"] = layout.frameworksRunpath
        }
        // C++ or Objective-C++ among the target's own sources brings the C++ runtime, as a
        // package's C++ target does (B-55).
        if objectiveC.compilesCxx {
            linkRequirements.append("        \(Self.quoted("\(target.name) C++")): SettingsLiteral(\(LinkRequirements.cxxRuntimeKey): 'true').output")
        }
        let linkedTrees = ["        '\(identity.moduleName) objects': compiler_\(name)().objects"] + objectTrees
            + target.staticDependencies.map(Self.staticObjectTree)
        let linkerInput = objectEntries.count == 1
            ? "[\(objectEntries[0])]"
            : "[\n" + objectEntries.map { "            \($0)" }.joined(separator: ",\n") + "\n        ]"
        // A test bundle has no entitlements of its own: it runs in its host, with the host's.
        let entitlements = isTestBundle ? nil : try simulatedEntitlements(identity: identity, settings: settings,
                                                                           projectFolder: target.projectFolder, targetName: target.name)
        let linker =
            "    SwiftLinker(\n" +
            "        configuration: ['config': \(configuration(namespace: Self.swiftLinkerNamespace, literals: linkerLiterals))],\n" +
            (objectEntries.isEmpty ? "" : "        input: \(linkerInput)") +
            (objectEntries.isEmpty ? "" : ",\n") + "        objectTrees: [\n" + linkedTrees.joined(separator: ",\n") + "\n        ]" +
            (linkRequirements.isEmpty ? "" : ",\n        linkRequirements: [\n" + linkRequirements.joined(separator: ",\n") + "\n        ]") +
            Self.wires("frameworkTrees", linkedFrameworkTrees) +
            (entitlements.map { ",\n        entitlements: ['entitlements': \($0)]" } ?? "") +
            (testHost.map { ",\n        bundleLoader: ['loader': \($0.executable)]" } ?? "") +
            "\n    )"
        let symbols = Self.debugSymbols(settings)
        if isTestHost || symbols.makesDSYM || symbols.strips {
            // Named, so the test bundles can link against it, and the dSYM and the strip read it.
            blocks.append("func executable_\(name)() =\n" + linker)
            var executable = "executable_\(name)().output"
            let executableWire = "[\(Self.quoted(identity.productName)): executable_\(name)().output]"
            if symbols.makesDSYM {
                // From the unstripped executable and the objects its debug map names, laid as
                // the link laid them; a product of its own beside the bundle, as Xcode's
                // archive keeps it.
                blocks.append(
                    "func dsym_\(name)() =\n" +
                    "    DSYMGenerator(\n" +
                    "        configuration: ['config': \(configuration(namespace: DSYMGeneratorConfiguration.settingNamespace, literals: [:]))],\n" +
                    "        executable: \(executableWire)" +
                    (objectEntries.isEmpty ? "" : ",\n        input: \(linkerInput)") +
                    ",\n        objectTrees: [\n" + linkedTrees.joined(separator: ",\n") + "\n        ]\n    )")
                blocks.append("product \(Self.quoted(target.productFileName + ".dSYM/")) = dsym_\(name)().dsym")
            }
            if symbols.strips {
                blocks.append(
                    "func stripped_\(name)() =\n" +
                    "    SymbolStripper(\n" +
                    "        configuration: ['config': \(configuration(namespace: SymbolStripperConfiguration.settingNamespace, literals: ["style": symbols.style]))],\n" +
                    "        executable: \(executableWire)\n    )")
                executable = "stripped_\(name)().output"
            }
            products.append(.file(path: layout.executablePath(named: identity.productName), expression: " " + executable))
        } else {
            products.append(.file(path: layout.executablePath(named: identity.productName), expression: "\n" + linker + ".output"))
        }
        // The dynamic ones embedded where the executable's runpath finds them, and signed
        // with the bundle on the Mac; and each of the project's own a copy-files phase
        // embeds, as the tree the project holds.
        let embeddedProjectFrameworks = frameworks.embedded.map {
            "        \(Self.quoted(($0 as NSString).lastPathComponent)): \(Self.frameworkTree(at: $0, projectFolder: target.projectFolder))"
        } + frameworks.builtEmbedded.map { "        \(Self.quoted($0)): \(Self.frameworkFunction(for: $0))().files" }
        if !embeddedFrameworkTrees.isEmpty || !embeddedProjectFrameworks.isEmpty {
            let inputs = embeddedFrameworkTrees + embeddedProjectFrameworks
            products.append(.tree(folder: layout.frameworksFolder, inputs: "\n" + inputs.joined(separator: ",\n") + "\n    "))
        }

        for (index, catalog) in resources.stringCatalogs.enumerated() {
            let fileName = (catalog.path as NSString).lastPathComponent
            blocks.append(
                "func strings_\(name)_\(index)() =\n" +
                "    StringCatalogCompiler(\n" +
                "        configuration: ['config': \(configuration(namespace: StringCatalogCompilerConfiguration.settingNamespace, literals: [:]))],\n" +
                "        catalog: ['\(fileName)': StaticFile(path: '\(catalog.path)').output]\n" +
                "    )")
            bundleTrees.append("'strings\(index)': strings_\(name)_\(index)().files")
        }

        // Interface Builder documents, each compiled by ibtool to what the app loads at the
        // place the document has in the bundle: `Base.lproj/MainMenu.xib` becomes
        // `Base.lproj/MainMenu.nib`, a storyboard a `.storyboardc` folder. The wire's key is
        // that place, which the compiler writes its tree under.
        if !resources.interfaceDocuments.isEmpty {
            let interfaceLiterals = ["minimumDeploymentTarget": identity.deploymentTarget,
                                     "targetDevices": identity.targetDevices,
                                     "module": identity.moduleName]
            let interfaceConfiguration = configuration(namespace: IBToolCompilerConfiguration.settingNamespace, literals: interfaceLiterals)
            for (index, document) in resources.interfaceDocuments.enumerated() {
                blocks.append(
                    "func interface_\(name)_\(index)() =\n" +
                    "    IBToolCompiler(\n" +
                    "        configuration: ['config': \(interfaceConfiguration)],\n" +
                    "        document: [\(Self.quoted(document.key)): StaticFile(path: \(Self.quoted(document.path))).output]\n" +
                    "    )")
                bundleTrees.append("'interface\(index)': interface_\(name)_\(index)().files")
            }
        }

        // Core Data models, each compiled by momc into the bundle's resources — a `.mom`, or a
        // versioned model's `.momd` — as the module the target's classes are in, with the
        // current version the project names (B-77 item 4).
        for (index, model) in resources.dataModels.enumerated() {
            var modelLiterals = ["platform": build.sdk,
                                 "minimumDeploymentTarget": identity.deploymentTarget,
                                 "module": identity.moduleName]
            if let currentVersion = model.currentVersion {
                modelLiterals["currentVersion"] = currentVersion
            }
            blocks.append(
                "func model_\(name)_\(index)() =\n" +
                "    CoreDataModelCompiler(\n" +
                "        configuration: ['config': \(configuration(namespace: CoreDataModelCompilerConfiguration.settingNamespace, literals: modelLiterals))],\n" +
                "        model: [\(Self.quoted(model.path)): Folder(path: \(Self.quoted(model.path))).manifest]\n" +
                "    )")
            bundleTrees.append("'model\(index)': model_\(name)_\(index)().files")
        }

        // A folder copied whole goes under its own place, its files one tree in the bundle's
        // resources.
        for (index, folder) in resources.copiedFolders.enumerated() {
            bundleTrees.append("'folder\(index)': FolderTreeBuilder(under: \(Self.quoted(folder.key)), "
                             + "folder: ['folder': Folder(path: \(Self.quoted(folder.path))).manifest]).files")
        }

        // Plain resources: what is neither source nor compiled, each at its place in the
        // bundle's resources.
        for file in resources.copiedFiles {
            products.append(.file(path: layout.resourcePath(at: file.key), expression: " StaticFile(path: \(Self.quoted(file.path))).output"))
        }

        // ── Info.plist ───────────────────────────────────────────────────────
        // The generated keys travel as one JSON dictionary: a plist key such as
        // `UISupportedInterfaceOrientations~ipad` is no formula identifier, and JSON
        // carries the arrays, dictionaries and booleans a plist has. The build settings a
        // `$(VAR)` may name travel the same way, every one the target evaluated: the
        // project's plist may name any of them, and the formula cannot read the plist.
        let plistProperties = try Self.infoPlistProperties(identity: identity, settings: settings, targetName: target.name,
                                                           entries: target.infoPlistEntries)
        let keysJSON        = plistProperties[InfoPlistBuilder.keysProperty] ?? "{}"
        let settingsJSON    = plistProperties[InfoPlistBuilder.buildSettingsProperty] ?? "{}"
        let base = target.infoPlistFile.map { "        base: ['base': StaticFile(path: \(Self.quoted($0))).output],\n" } ?? ""
        // A signed bundle's plist says what built it, as Xcode's processing adds over the
        // target's file, and a device's names the architecture it requires: App Store
        // Connect refuses an archive without either.
        if layout.isSigned {
            partials.append("'buildEnvironment': BuildEnvironmentKeys(configuration: ['config': "
                            + "\(configuration(namespace: BuildEnvironmentKeysConfiguration.settingNamespace, literals: [:]))]).plist")
        }
        let required = build.sdk == "iphoneos" ? "        \(InfoPlistBuilder.requiredArchitectureProperty): 'arm64',\n" : ""
        blocks.append(
            "func infoPlist_\(name)() =\n" +
            "    InfoPlistBuilder(\n" +
            "        keys: '\(keysJSON)',\n" +
            "        \(InfoPlistBuilder.buildSettingsProperty): '\(settingsJSON)',\n" +
            required +
            base +
            "        partials: [\(partials.joined(separator: ", "))]\n" +
            "    )")
        products.append(.file(path: layout.infoPlistPath, expression: " infoPlist_\(name)().\(InfoPlistBuilder.output)"))
        // An application's `PkgInfo`, the package type and the creator code from the plist
        // as built (`APPL????`), which Xcode writes beside the plist (B-77).
        if settings["GENERATE_PKGINFO_FILE"] == "YES" {
            products.append(.file(path: layout.pkgInfoPath, expression: " infoPlist_\(name)().\(InfoPlistBuilder.pkgInfo)"))
        }

        // ── copy-files phases (B-77) ─────────────────────────────────────────
        // What a copy-files phase puts into the bundle, copied there as well as wherever its
        // own type puts it: a file under its name, a folder whole. A destination outside the
        // bundle is not the bundle's, and said so.
        for (index, copy) in target.phaseCopies.enumerated() {
            switch copy {
            case .outside(let note):
                blocks.append("// \(note)")
            case .folder(let destination, let folderName, let source):
                products.append(.tree(folder: destination, inputs: "'copied\(index)': FolderTreeBuilder(under: \(Self.quoted(folderName)), "
                                      + "folder: ['folder': Folder(path: \(Self.quoted(source))).manifest]).files"))
            case .file(let destination, let fileName, let source):
                let path = destination.isEmpty ? fileName : "\(destination)/\(fileName)"
                products.append(.file(path: path, expression: " StaticFile(path: \(Self.quoted(source))).output"))
            }
        }

        // The resource bundles of the packages the target links, each under its own
        // `<Package>_<Target>.bundle/` (B-77): the package's formula carries them as one
        // tree per product, empty when no target has resources, so every product is named.
        // A Mac bundle's are laid out as Mac bundles, with `Contents/Resources/` and an
        // Info.plist, as Xcode lays them out.
        for product in packageProducts.sorted() {
            let bundles = layout.isShallow ? FormulaIdentifier.bundlesFunc(forProduct: product)
                                           : FormulaIdentifier.macBundlesFunc(forProduct: product)
            bundleTrees.append("'\(bundles)': \(bundles)().files")
        }

        if !bundleTrees.isEmpty {
            products.append(.tree(folder: layout.resourcesFolder, inputs: bundleTrees.joined(separator: ", ")))
        }

        return BundleParts(blocks: blocks, parts: BundleParts.mergingTrees(products), buildSettingsJSON: settingsJSON)
    }

    // MARK: - Helpers

    /// `,\n        <port>: [\n<items>\n        ]`, or nothing for no items: one port of a call
    /// laid out as the emitter lays them, each item already indented.
    static func wires(_ port: String, _ items: [String]) -> String {
        items.isEmpty ? "" : ",\n        \(port): [\n" + items.joined(separator: ",\n") + "\n        ]"
    }

    /// A compile's wire to what its preprocess made of the source's modules: the `.pcm` files
    /// built with `explicitModules`, which the compile loads again, or the empty file (#276).
    static func precompiledModulesWire(_ preprocessed: String) -> String {
        ", precompiledModules: ['modules': \(preprocessed).precompiledModules]"
    }

    /// `func <name>() = TreeBuilder(…).files` over files by their key in the tree and their
    /// path in the input file system.
    static func treeBuilder(named name: String, files: [(key: String, path: String)]) -> String {
        "func \(name)() =\n" +
        "    TreeBuilder(input: [\n" +
        files.map { "        \(quoted($0.key)): StaticFile(path: \(quoted($0.path))).output" }.joined(separator: ",\n") +
        "\n    ]).files"
    }

    /// The sandbox folder the headers a build writes are laid under — the `-Swift.h` — as
    /// Xcode's `DerivedSources` is a search path.
    static let generatedHeadersFolder = "derived-headers"

    /// The `headerTrees` wire of the Objective-C interface `compiler` writes: by its name,
    /// as Xcode's `DerivedSources` holds it, and under the product, `<SPMySQL/SPMySQL-Swift.h>`,
    /// as a framework's own sources import it from its headers (B-77 item 4). The header
    /// guards itself, so the two are one import.
    static func generatedHeaders(_ headerName: String, product: String, compiler: String) -> String {
        "'\(generatedHeadersFolder)': TreeBuilder(input: [\(quoted(headerName)): \(compiler)().objectiveCHeader, "
            + "\(quoted("\(product)/\(headerName)")): \(compiler)().objectiveCHeader]).files"
    }

    /// A framework of the project's tree, relative to its folder, as the tree it is, under
    /// its own name: `FolderTreeBuilder` keeps a versioned framework's links as links.
    static func frameworkTree(at path: String, projectFolder: String) -> String {
        "FolderTreeBuilder(under: \(quoted((path as NSString).lastPathComponent)), "
            + "folder: ['folder': Folder(path: \(quoted("\(projectFolder)/\(path)"))).manifest]).files"
    }

    /// `func <name>() = TreeMerger(…).files` over the frameworks at `frameworks`, relative to
    /// the project's folder, each by its path.
    static func frameworkMerger(named name: String, frameworks: [String], projectFolder: String) -> String {
        "func \(name)() =\n" +
        "    TreeMerger(input: [\n" +
        frameworks.map { "        \(quoted($0)): \(frameworkTree(at: $0, projectFolder: projectFolder))" }.joined(separator: ",\n") +
        "\n    ]).files"
    }

    /// Swift converter emits, and the selector alone when there are no values to lay.
    func configuration(namespace: String, literals: [String: String]) -> String {
        let settings = "ConfigMerger(base: ['machine': StaticFile(path: '\(build.root)/semel.machine.config').output], "
                     + "override: ['project': StaticFile(path: '\(build.root)/semel.config').output]).output"
        let selector = "ConfigFilter(prefix: '\(namespace)', input: ['config': \(settings)]).output"
        guard !literals.isEmpty else {
            return selector
        }
        let rendered = literals.sorted { $0.key < $1.key }
            .map { "\($0.key): \(Self.quoted($0.value))" }
            .joined(separator: ", ")
        return "ConfigMerger(base: ['\(SettingsNodes.literalsBaseWire)': \(selector)], "
             + "override: ['\(SettingsNodes.literalsOverrideWire)': SettingsLiteral(\(rendered)).output]).output"
    }

    /// A formula string literal is delimited by either quote and has no escapes, so a
    /// value takes whichever quote it does not contain. One with both loses its
    /// apostrophes to the typographic kind — the one case the language cannot spell.
    static func quoted(_ value: String) -> String {
        if !value.contains("'") {
            return "'\(value)'"
        }
        if !value.contains("\"") {
            return "\"\(value)\""
        }
        return "'\(value.replacingOccurrences(of: "'", with: "\u{2019}"))'"
    }

    /// A JSON dictionary fit for a single-quoted literal: sorted, so the formula is the
    /// same on every run, and with every apostrophe written as `'`, which JSON
    /// allows and the formula lexer never sees as a quote.
    static func json(_ dictionary: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "'", with: "\\u0027")
    }

    /// What a target's `InfoPlistBuilder` is given besides its base and partials: the keys
    /// Xcode's processing supplies, and every setting a `$(VAR)` in the project's file may
    /// name, each a JSON dictionary. `entries` are the front end's own plist content — what
    /// Tuist writes into the file it generates — beneath what Xcode's processing adds.
    static func infoPlistProperties(identity: TargetIdentity, settings: XcodeBuildSettings,
                                    targetName: String, entries: [String: PlistValue] = [:]) throws -> [String: String] {
        let identityValues = ["PRODUCT_NAME": identity.productName,
                              "PRODUCT_BUNDLE_IDENTIFIER": identity.bundleIdentifier,
                              "PRODUCT_MODULE_NAME": identity.moduleName,
                              "TARGET_NAME": targetName]
        let buildSettings = settings.values.merging(identityValues) { _, identityValue in identityValue }
        let keys = entries.mapValues(\.propertyListObject)
            .merging(identity.generatedInfoPlistKeys(settings: settings)) { _, processing in processing }
        return [InfoPlistBuilder.keysProperty:          try json(keys),
                InfoPlistBuilder.buildSettingsProperty: try json(buildSettings)]
    }

    /// `LexGenerator`'s namespace, which the node pins: named rather than imported, as the
    /// clang nodes are.
    static let lexGeneratorNamespace = "clang.lexGenerator"

    /// The clang nodes a target's C-family sources are built through. Named rather than
    /// imported, as the Swift nodes are.
    static let clangPreprocessorNamespace = derivedSettingNamespace(forTypeName: "ClangPreprocessor")
    static let clangCompilerNamespace     = derivedSettingNamespace(forTypeName: "ClangCompiler")

    /// What a target's Objective-C, C and C++ come to in its formula: the sources to
    /// compile, the folders their preprocessor searches, the settings both clang stages
    /// take, and the bridging header its Swift imports with the headers beside it.
    struct ObjectiveCSources {
        /// Every C-family source, by its path in the input file system, sorted.
        var sources: [String] = []
        /// The scanners lex writes, each by the path it is built under in the input file
        /// system — beside its description, where Xcode's `DerivedSources` would hold it —
        /// with its description's (B-77 item 4). Sorted.
        var generatedSources: [(path: String, description: String)] = []

        /// Whether anything is built through clang: a source, or a scanner lex writes.
        var hasSources: Bool { !sources.isEmpty || !generatedSources.isEmpty }
        /// The preprocessor's header folders, `-I` each: the target's synchronized folders,
        /// and the folders its header search paths name (B-77 item 4). Sorted.
        var headerFolders: [String] = []
        /// `GCC_PREFIX_HEADER`, by its path in the input file system (B-77 item 4).
        var prefixHeader: String?
        /// Search-path entries naming no folder of the project, which the formula says it
        /// leaves out.
        var searchPathsOutside: [String] = []
        var preprocessorLiterals: [String: String] = [:]
        var compilerLiterals: [String: String] = [:]
        /// `GCC_PREPROCESSOR_DEFINITIONS`, one `NAME` or `NAME=value` each.
        var defines: [String] = []
        /// `OTHER_CFLAGS`, as words.
        var otherFlags: [String] = []
        /// The flags a source has of its own, by its path in the input file system.
        var fileFlags: [String: [String]] = [:]
        var compilesCxx = false
        /// `SWIFT_OBJC_BRIDGING_HEADER`, relative to the project's folder.
        var bridgingHeader: String?
        /// Every header in the target's synchronized folders and every header the project's
        /// groups reference, by its path relative to the project's folder (the key) and in
        /// the input file system (the path). Sorted. What Xcode's header map finds a quoted
        /// import in (B-77 item 4).
        /// The bridging header among them: the Objective-C interface of the target's Swift
        /// imports it by name, and the Swift compiler places it once.
        var headers: [(key: String, path: String)] = []

        /// The preprocessor's literals for a source with flags of its own: the target's
        /// `OTHER_CFLAGS`, then the source's.
        func preprocessorLiterals(adding flags: [String]) -> [String: String] {
            Self.withArguments(preprocessorLiterals, otherFlags + flags)
        }

        /// The compiler's, the same less what only the preprocessor may act on.
        func compilerLiterals(adding flags: [String]) -> [String: String] {
            Self.withArguments(compilerLiterals, AppleTargetEmitter.compileStageFlags(otherFlags + flags))
        }

        static func withArguments(_ literals: [String: String], _ flags: [String]) -> [String: String] {
            var literals = literals
            literals["arguments"] = flags.isEmpty ? nil : flags.joined(separator: ",")
            return literals
        }
    }

    /// Xcode passes `OTHER_CFLAGS` and a source's own flags to the one clang that
    /// preprocesses and compiles it; here the two are separate nodes, and each takes them
    /// all — a `-D` defines nothing in text already preprocessed, a warning flag the
    /// preprocessor has no use for is one it ignores — but for a file forced in ahead of
    /// the source (`-include`, `-imacros`), which the compiler would take in a second time,
    /// and which the preprocessed text already holds.
    static func compileStageFlags(_ flags: [String]) -> [String] {
        var kept: [String] = []
        var skipsNext = false
        for flag in flags {
            if skipsNext {
                skipsNext = false
                continue
            }
            if flag == "-include" || flag == "-imacros" {
                skipsNext = true
                continue
            }
            if flag.hasPrefix("-include") || flag.hasPrefix("-imacros") {
                continue
            }
            kept.append(flag)
        }
        return kept
    }

    /// A path setting relative to the project's folder: `Mac/App-Bridging-Header.h` as it
    /// is, and `$(SRCROOT)/Mac/App-Bridging-Header.h` without the variable, which names
    /// the project's folder and is not among the settings evaluated here.
    static func projectRelativePath(_ setting: String) -> String {
        for prefix in ["$(SRCROOT)/", "${SRCROOT}/", "$(PROJECT_DIR)/", "${PROJECT_DIR}/"] where setting.hasPrefix(prefix) {
            return String(setting.dropFirst(prefix.count))
        }
        return setting
    }
}

/// A target's identity for one build: the values every part of its bundle agrees on.
struct TargetIdentity {
    let productName: String
    let moduleName: String
    let bundleIdentifier: String
    let bundleName: String
    let deploymentTarget: String
    /// The triple the compiler and linker build for.
    let target: String
    let targetDevices: String
    let languageMode: String?
    let packageType: String
    let sdk: String
    /// A UI-test bundle's plist says so, which is how its runner knows to drive an
    /// application from outside rather than test from within one.
    let containsUITests: Bool

    init(target: AppleTarget, settings: XcodeBuildSettings, sdk: String) throws {
        productName = settings["PRODUCT_NAME"] ?? target.name
        containsUITests = target.isUITestBundle
        moduleName = settings["PRODUCT_MODULE_NAME"] ?? FormulaIdentifier.sanitized(productName)
        bundleIdentifier = settings["PRODUCT_BUNDLE_IDENTIFIER"] ?? "$(PRODUCT_BUNDLE_IDENTIFIER)"
        bundleName = target.productFileName
        self.sdk = sdk
        packageType = settings["PRODUCT_BUNDLE_PACKAGE_TYPE"] ?? (target.isExtension ? "XPC!" : "APPL")

        let deploymentKey = sdk.hasPrefix("macosx") ? "MACOSX_DEPLOYMENT_TARGET" : "IPHONEOS_DEPLOYMENT_TARGET"
        let deployment = settings[deploymentKey] ?? "17.0"
        deploymentTarget = deployment
        switch sdk {
        case "iphonesimulator": self.target = "arm64-apple-ios\(deployment)-simulator"
        case "iphoneos":        self.target = "arm64-apple-ios\(deployment)"
        default:                self.target = "arm64-apple-macosx\(deployment)"
        }

        // A macOS build is for the Mac whatever the device family says: a multiplatform
        // target keeps `1,2` for its iOS side, and actool for `macosx` takes only `mac`.
        let families = (settings["TARGETED_DEVICE_FAMILY"] ?? "1,2").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let devices = families.compactMap { family -> String? in
            switch family {
            case "1": return "iphone"
            case "2": return "ipad"
            case "6": return "mac"
            default: return nil
            }
        }
        if sdk.hasPrefix("macosx") {
            targetDevices = "mac"
        } else {
            targetDevices = devices.isEmpty ? "iphone,ipad" : devices.joined(separator: ",")
        }

        // `6.0` → `6`: the compiler takes the major mode; nothing declared is nothing.
        languageMode = settings["SWIFT_VERSION"].flatMap { $0.split(separator: ".").first.map(String.init) }
    }

    /// The plist Xcode generates when `GENERATE_INFOPLIST_FILE` is set — the keys a bundle
    /// cannot install without, and every `INFOPLIST_KEY_*` with its prefix stripped —
    /// typed as a plist types them, for the emitter to write as JSON.
    ///
    /// Over a project's own file that is not generated, Xcode adds the platform's keys and
    /// leaves the bundle's identity and version to the file: CodeEdit's says
    /// `CFBundleShortVersionString = 0.3.6` beside `MARKETING_VERSION = "Change in
    /// Info.plist"`, and its app and extension come out of Xcode as 0.3.6 (B-77).
    func generatedInfoPlistKeys(settings: XcodeBuildSettings) -> [String: Any] {
        var keys: [String: Any] = ["DTPlatformName": sdk]
        let hasOwnFile = !(settings["INFOPLIST_FILE"] ?? "").isEmpty
        if settings["GENERATE_INFOPLIST_FILE"] == "YES" || !hasOwnFile {
            keys.merge([
                "CFBundleDevelopmentRegion": settings["DEVELOPMENT_LANGUAGE"] ?? "en",
                "CFBundleExecutable": productName,
                "CFBundleIdentifier": bundleIdentifier,
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": productName,
                "CFBundlePackageType": packageType,
                "CFBundleShortVersionString": settings["MARKETING_VERSION"] ?? "1.0",
                "CFBundleVersion": settings["CURRENT_PROJECT_VERSION"] ?? "1",
            ]) { _, identity in identity }
        }
        // The deployment target under the key each platform reads, and the device
        // families only where there are any: a Mac bundle has neither `UIDeviceFamily`
        // nor `MinimumOSVersion`, and a stray one is what LaunchServices refuses.
        switch sdk {
        case "iphonesimulator":
            keys["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
            keys["LSRequiresIPhoneOS"] = true
            keys["MinimumOSVersion"] = deploymentTarget
        case "iphoneos":
            keys["CFBundleSupportedPlatforms"] = ["iPhoneOS"]
            keys["LSRequiresIPhoneOS"] = true
            keys["MinimumOSVersion"] = deploymentTarget
        default:
            keys["CFBundleSupportedPlatforms"] = ["MacOSX"]
            keys["LSMinimumSystemVersion"] = deploymentTarget
        }
        let families = targetDevices.split(separator: ",").compactMap { $0 == "iphone" ? 1 : $0 == "ipad" ? 2 : nil }
        if !families.isEmpty {
            keys["UIDeviceFamily"] = families
        }
        if containsUITests {
            keys["XCTContainsUITests"] = true
        }

        // Sorted: two settings can name one plist key — `UILaunchScreen_Generation` and a
        // literal `UILaunchScreen`, `UISupportedInterfaceOrientations_iPad` and
        // `UISupportedInterfaceOrientations~ipad` — and the last one written wins. A
        // Dictionary's iteration order is seeded per process, so an unsorted walk would
        // put a different value in the emitted formula from one run to the next (B-04).
        // Only when the plist is generated: with `GENERATE_INFOPLIST_FILE = NO` Xcode
        // reads the project's file alone and passes these over, and CodeEdit's
        // `INFOPLIST_KEY_NSPrincipalClass` names a class its app does not have, which
        // `NSApplicationMain` exits on (B-77).
        guard settings["GENERATE_INFOPLIST_FILE"] == "YES" else {
            return keys
        }
        // A setting defined empty — `INFOPLIST_KEY_NSHumanReadableCopyright = ""` — is no key
        // in the plist Xcode writes.
        for (setting, value) in settings.values.sorted(by: { $0.key < $1.key })
        where setting.hasPrefix("INFOPLIST_KEY_") && !value.isEmpty {
            let key = String(setting.dropFirst("INFOPLIST_KEY_".count))
            switch key {
            case let generation where generation.hasSuffix("_Generation"):
                // `UILaunchScreen_Generation = YES` stands for an empty `UILaunchScreen`
                // dictionary; the scene manifest for its one required key.
                guard value == "YES" else { continue }
                let generated = String(generation.dropLast("_Generation".count))
                keys[generated] = generated == "UIApplicationSceneManifest" ? ["UIApplicationSupportsMultipleScenes": true] : [:]
            case let iPad where iPad.hasSuffix("_iPad"):
                let plistKey = String(iPad.dropLast("_iPad".count)) + "~ipad"
                keys[plistKey] = Self.typedValue(value, forKey: plistKey)
            case let iPhone where iPhone.hasSuffix("_iPhone"):
                let plistKey = String(iPhone.dropLast("_iPhone".count)) + "~iphone"
                keys[plistKey] = Self.typedValue(value, forKey: plistKey)
            default:
                keys[key] = Self.typedValue(value, forKey: key)
            }
        }
        return keys
    }

    /// The keys whose setting is a space-separated list and whose plist value is an array.
    private static let arrayKeys: Set<String> = [
        "UISupportedInterfaceOrientations", "UISupportedInterfaceOrientations~ipad", "UISupportedInterfaceOrientations~iphone",
        "UIBackgroundModes", "UIRequiredDeviceCapabilities", "LSApplicationQueriesSchemes",
    ]

    /// `YES`/`NO` are booleans and a list key's words are an array; everything else is
    /// the string it is.
    private static func typedValue(_ value: String, forKey key: String) -> Any {
        if arrayKeys.contains(key) {
            return value.split(separator: " ").map(String.init)
        }
        if value == "YES" { return true }
        if value == "NO" { return false }
        return value
    }
}
