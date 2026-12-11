//
//  TuistConversionTests.swift
//  SemelTuistTests
//
//  What Tuist's generator would write for a manifest, reproduced: the settings of each
//  level, the Info.plist it generates, its globs expanded; and the formula and the waiting
//  of the converter that writes it.
//

import Foundation
import SemelApple
import SemelDatabaseModels
import SemelNodeKit
@testable import SemelTuist
import XCTest

final class TuistConversionTests: SemelTuistTestCase {

    private var helloTuist: TuistProjectDescription {
        get throws { try TuistManifestDump.project(fromJSON: Dumps.helloTuist, callerRoot: RecordingToolRunner.sandboxPath) }
    }

    private let debug = TuistConfiguration(name: "Debug", isDebug: true, settings: [:], xcconfig: nil)

    // MARK: - Settings

    /// The values `tuist generate` 4.219.0 wrote into the fixture's project file for the
    /// app's Debug configuration, read back from it, and what Xcode makes of the two levels.
    func test_theAppsSettingsAreTheOnesTuistWritesAndXcodeEvaluates() throws {
        let project = try helloTuist
        let app = try XCTUnwrap(project.targets.first)
        let targetLevel = TuistBuildSettings.targetLevel(target: app, project: project, configuration: debug,
                                                         infoPlistPath: "Derived/InfoPlists/HelloTuist-Info.plist")

        XCTAssertEqual(targetLevel["SWIFT_VERSION"], .string("5"))
        XCTAssertEqual(targetLevel["SWIFT_ACTIVE_COMPILATION_CONDITIONS"], .array(["$(inherited)", "DEBUG"]))
        XCTAssertEqual(targetLevel["SWIFT_OPTIMIZATION_LEVEL"], .string("-Onone"))
        XCTAssertEqual(targetLevel["TARGETED_DEVICE_FAMILY"], .string("1,2"))
        XCTAssertEqual(targetLevel["IPHONEOS_DEPLOYMENT_TARGET"], .string("18.0"))
        XCTAssertEqual(targetLevel["SDKROOT"], .string("iphoneos"))
        XCTAssertEqual(targetLevel["SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD"], .string("YES"))
        XCTAssertEqual(targetLevel["ASSETCATALOG_COMPILER_APPICON_NAME"], .string("AppIcon"))
        XCTAssertEqual(targetLevel["LD_RUNPATH_SEARCH_PATHS"], .array(["$(inherited)", "@executable_path/Frameworks"]))
        XCTAssertEqual(targetLevel["INFOPLIST_FILE"], .string("Derived/InfoPlists/HelloTuist-Info.plist"))
        XCTAssertNil(targetLevel["MACH_O_TYPE"])

        let emitter = TuistFormulaEmitter(project: project, build: build(), listing: .init())
        let settings = emitter.settings(of: app, product: .application)
        XCTAssertEqual(settings["SWIFT_ACTIVE_COMPILATION_CONDITIONS"], "DEBUG", "the project level has none to inherit")
        XCTAssertEqual(settings["DEAD_CODE_STRIPPING"], "YES", "from the project level")
        XCTAssertEqual(settings["PRODUCT_NAME"], "HelloTuist")
        XCTAssertEqual(settings["PRODUCT_MODULE_NAME"], "HelloTuist")
        XCTAssertEqual(settings["IPHONEOS_DEPLOYMENT_TARGET"], "18.0")
        XCTAssertEqual(settings["TARGETED_DEVICE_FAMILY"], "1,2")
    }

    /// The two levels are evaluated by the Xcode converter's own rules, over what Xcode
    /// sets beneath every project: its defaults, and what it sets for the kind of target.
    func test_theLevelsAreEvaluatedOverWhatXcodeSetsBeneathEveryProject() throws {
        let project = try helloTuist
        let emitter = TuistFormulaEmitter(project: project, build: build(), listing: .init())
        let app = emitter.settings(of: try XCTUnwrap(project.targets.first), product: .application)
        let framework = emitter.settings(of: try XCTUnwrap(project.targets.last), product: .staticFramework)

        XCTAssertEqual(app["SWIFT_ENABLE_BARE_SLASH_REGEX"], "YES", "Xcode's default, which no level of the project names")
        XCTAssertEqual(app["GENERATE_PKGINFO_FILE"], "YES", "an application's bundle has a PkgInfo")
        XCTAssertEqual(app["PRODUCT_BUNDLE_PACKAGE_TYPE"], "APPL")
        XCTAssertEqual(framework["GENERATE_PKGINFO_FILE"], "NO")
        XCTAssertEqual(framework["PRODUCT_BUNDLE_PACKAGE_TYPE"], "FMWK")
    }

    func test_theStaticFrameworksSettingsAreAFrameworks() throws {
        let project = try helloTuist
        let framework = try XCTUnwrap(project.targets.last)
        let targetLevel = TuistBuildSettings.targetLevel(target: framework, project: project, configuration: debug,
                                                         infoPlistPath: "Derived/InfoPlists/GreetingKit-Info.plist")

        XCTAssertEqual(targetLevel["MACH_O_TYPE"], .string("staticlib"))
        XCTAssertEqual(targetLevel["DEFINES_MODULE"], .string("YES"))
        XCTAssertEqual(targetLevel["PRODUCT_NAME"], .string("GreetingKit"), "derived, over the default's $(TARGET_NAME:c99extidentifier)")
        XCTAssertEqual(targetLevel["CODE_SIGN_IDENTITY"], .string(""))
    }

    func test_aLayerNamingInheritedJoinsTheOneBelowAndOneWithoutReplacesIt() {
        var settings: [String: TuistSettingValue] = ["FLAGS": .array(["-a"]), "NAME": .string("old")]
        TuistBuildSettings.extend(&settings, with: ["FLAGS": .array(["$(inherited)", "-b"]), "NAME": .string("new")])

        XCTAssertEqual(settings["FLAGS"], .array(["$(inherited)", "-a", "-b"]))
        XCTAssertEqual(settings["NAME"], .string("new"))
    }

    func test_essentialDefaultsKeepOnlyTheEssentialKeysLessTheExcluded() {
        let filtered = TuistBuildSettings.filtered(["SDKROOT": .string("iphoneos"), "ENABLE_PREVIEWS": .string("YES"),
                                                    "SWIFT_VERSION": .string("5")],
                                                   by: .essential(excluding: ["SWIFT_VERSION"]),
                                                   essential: TuistBuildSettings.essentialTargetKeys)
        XCTAssertEqual(filtered, ["SDKROOT": .string("iphoneos")])
    }

    func test_referencesAreResolvedWithXcodesIdentifierOperator() {
        let settings = XcodeBuildSettings.evaluated(levels: [["PRODUCT_NAME": "$(TARGET_NAME:c99extidentifier)"], ["TARGET_NAME": "My-App"]],
                                                    product: .application, developmentLanguage: "en",
                                                    sdk: "iphonesimulator", configuration: "Debug")
        XCTAssertEqual(settings["PRODUCT_NAME"], "My_App")
    }

    // MARK: - Info.plist

    func test_theGeneratedPlistIsTuistsDefaultsForAnIOSApplicationWithTheManifestsKeys() throws {
        let app = try XCTUnwrap(try helloTuist.targets.first)
        guard case .extendingDefault(let entries) = app.infoPlist else {
            return XCTFail("the fixture extends the default")
        }
        let content = try XCTUnwrap(TuistGeneratedInfoPlist.defaultContent(target: app, extendedWith: entries))

        XCTAssertEqual(content["CFBundlePackageType"], .string("APPL"))
        XCTAssertEqual(content["CFBundleExecutable"], .string("$(EXECUTABLE_NAME)"))
        XCTAssertEqual(content["UIRequiredDeviceCapabilities"], .array([.string("armv7")]))
        XCTAssertEqual(content["CFBundleDisplayName"], .string("Hello Tuist"))
        XCTAssertNotNil(content["UISupportedInterfaceOrientations~ipad"], "the destinations hold an iPad")
        XCTAssertNil(content["NSHumanReadableCopyright"], "designed for iPad on a Mac is not a Mac destination")
        XCTAssertNil(TuistGeneratedInfoPlist.defaultContent(target: try XCTUnwrap(try TuistManifestDump.project(
            fromJSON: Dumps.rich, callerRoot: "/").targets.last), extendedWith: [:]), "a library has no plist")
    }

    // MARK: - Globs

    func test_globsMatchAsTuistsDo() {
        XCTAssertTrue(TuistGlob(pattern: "App/Sources/**").matches("App/Sources/Deep/File.swift"))
        XCTAssertTrue(TuistGlob(pattern: "App/Sources/**/*.swift").matches("App/Sources/File.swift"))
        XCTAssertFalse(TuistGlob(pattern: "App/Sources/*.swift").matches("App/Sources/Deep/File.swift"))
        XCTAssertTrue(TuistGlob(pattern: "App/{Sources,Shared}/*.swift").matches("App/Shared/File.swift"))
        XCTAssertTrue(TuistGlob(pattern: "App/?.swift").matches("App/A.swift"))
        XCTAssertFalse(TuistGlob(pattern: "App/**").matches("App/.hidden/File.swift"), "a wildcard enters no hidden folder")
        XCTAssertFalse(TuistGlob(pattern: "App/*").matches("App/.DS_Store"))
        XCTAssertEqual(TuistGlob(pattern: "App/Sources/**/*.swift").fixedPrefix, "App/Sources")
    }

    // MARK: - The formula

    private func build(sdk: String = "iphonesimulator") -> TuistFormulaEmitter.Build {
        TuistFormulaEmitter.Build(root: "input:/repo", projectFolder: "input:/repo", configuration: debug, sdk: sdk)
    }

    private var fixtureListing: TuistFormulaEmitter.Listing {
        TuistFormulaEmitter.Listing(files: ["App/Resources/Assets.xcassets/AccentColor.colorset/Contents.json",
                                            "App/Resources/Assets.xcassets/Contents.json",
                                            "App/Resources/en.lproj/Localizable.strings",
                                            "App/Resources/greeting.txt",
                                            "App/Sources/HelloTuistApp.swift",
                                            "GreetingKit/Sources/Greeting.swift"],
                                    folders: [])
    }

    func test_theFormulaBuildsTheAppWithTheStaticFrameworkLinkedIn() throws {
        var emitter = TuistFormulaEmitter(project: try helloTuist, build: build(), listing: fixtureListing)
        let formula = try emitter.formula()

        XCTAssertTrue(formula.contains("func compiler_GreetingKit() =\n    SwiftCompiler("))
        XCTAssertTrue(formula.contains("'GreetingKit/Sources/Greeting.swift': StaticFile(path: 'input:/repo/GreetingKit/Sources/Greeting.swift').output"))
        XCTAssertTrue(formula.contains("'GreetingKit': TreeBuilder(input: ['GreetingKit.swiftmodule': compiler_GreetingKit().swiftmodule]).files"),
                      "the app compiles against the framework's module")
        XCTAssertTrue(formula.contains("'GreetingKit objects': compiler_GreetingKit().objects"), "and links its objects")
        XCTAssertTrue(formula.contains("emitsModule: 'false'"), "nothing imports an application's module")
        XCTAssertTrue(formula.contains("languageMode: '5', moduleName: 'HelloTuist'"), formula)
        XCTAssertTrue(formula.contains("target: 'arm64-apple-ios18.0-simulator'"))
        XCTAssertTrue(formula.contains("defines: 'DEBUG'"))
        XCTAssertTrue(formula.contains("arguments: '-Xlinker,-dead_strip', linkage: 'executable', outputName: 'HelloTuist'"))
        XCTAssertTrue(formula.contains("'Assets.xcassets': Folder(path: 'input:/repo/App/Resources/Assets.xcassets').manifest"),
                      "a catalog is compiled whole, never its files")
        XCTAssertTrue(formula.contains("product 'HelloTuist.app/greeting.txt' = StaticFile(path: 'input:/repo/App/Resources/greeting.txt').output"),
                      "a plain resource at the bundle's root")
        XCTAssertTrue(formula.contains("product 'HelloTuist.app/en.lproj/Localizable.strings' = "
                                       + "StaticFile(path: 'input:/repo/App/Resources/en.lproj/Localizable.strings').output"),
                      "a localized one under its language")
        XCTAssertTrue(formula.contains("product 'HelloTuist.app/HelloTuist' =\n    SwiftLinker("))
        XCTAssertTrue(formula.contains("product 'HelloTuist.app/Info.plist' = infoPlist_HelloTuist().plist"))
        XCTAssertTrue(formula.contains("product 'HelloTuist.app/PkgInfo' = infoPlist_HelloTuist().pkgInfo"))
        XCTAssertTrue(formula.contains("\"UIDeviceFamily\":[1,2]"))
        XCTAssertTrue(formula.contains("\"CFBundleDisplayName\":\"Hello Tuist\""))
        XCTAssertTrue(formula.contains("\"MinimumOSVersion\":\"18.0\""))
        XCTAssertEqual(emitter.notices,
                       ["Tuist's synthesized accessors (TuistBundle+, TuistAssets+, TuistStrings+) are not generated yet"])

        var again = TuistFormulaEmitter(project: try helloTuist, build: build(), listing: fixtureListing)
        XCTAssertEqual(try again.formula(), formula, "one manifest, one formula")
    }

    /// Decision 5: a static framework's archive is no product. Its module and objects reach
    /// the application that links it, and nothing publishes the archive itself.
    func test_aStaticTargetsArchiveIsNoProductOfItsOwn() throws {
        var emitter = TuistFormulaEmitter(project: try helloTuist, build: build(), listing: fixtureListing)
        let formula = try emitter.formula()

        XCTAssertFalse(formula.contains("GreetingKit.framework"), formula)
        XCTAssertFalse(formula.contains("linkage: 'staticArchive'"), formula)
        XCTAssertTrue(formula.contains("func compiler_GreetingKit() =\n    SwiftCompiler("), "its compile is still there for the app")
    }

    /// A target of `product` for `destinations`, with what the tests set.
    private func target(_ name: String, _ product: TuistProduct, destinations: [String] = ["iPhone"],
                        deploymentTargets: [String: String] = ["iOS": "18.0"], resources: [String] = [],
                        dependencies: [TuistDependency] = []) -> TuistTarget {
        TuistTarget(name: name, product: product, productName: nil, bundleId: "dev.semel.\(name.lowercased())",
                    destinations: destinations, deploymentTargets: deploymentTargets, infoPlist: .extendingDefault([:]),
                    sources: [TuistSourceGlob(glob: TuistPath(path: "\(name)/Sources/**", anchor: .manifest), excluding: [], compilerFlags: nil)],
                    resources: resources.map { .glob(pattern: TuistPath(path: $0, anchor: .manifest), excluding: []) },
                    dependencies: dependencies, settings: nil)
    }

    private func project(_ targets: [TuistTarget]) -> TuistProjectDescription {
        TuistProjectDescription(name: "Probe", settings: nil, targets: targets, disablesBundleAccessors: true,
                                disablesSynthesizedResourceAccessors: true, unsupported: [])
    }

    /// A string catalog among an application's resources is compiled into its languages'
    /// folders, as the Xcode converter compiles one.
    func test_aStringCatalogAmongTheResourcesIsCompiled() throws {
        let listing = TuistFormulaEmitter.Listing(files: ["App/Resources/Localizable.xcstrings", "App/Sources/App.swift"], folders: [])
        var emitter = TuistFormulaEmitter(project: project([target("App", .app, resources: ["App/Resources/**"])]),
                                          build: build(), listing: listing)
        let formula = try emitter.formula()

        XCTAssertTrue(formula.contains("StringCatalogCompiler("), formula)
        XCTAssertTrue(formula.contains("catalog: ['Localizable.xcstrings': StaticFile(path: 'input:/repo/App/Resources/Localizable.xcstrings').output]"))
        XCTAssertEqual(emitter.notices, [])
    }

    /// A Mac application is one tree, signed once it is whole, as the Xcode converter
    /// builds a Mac application, and the optional SDK framework it names is linked weakly.
    func test_aMacApplicationIsSignedAndAnOptionalFrameworkLinkedWeakly() throws {
        let app = target("App", .app, destinations: ["mac"], deploymentTargets: ["macOS": "15.0"],
                         dependencies: [.sdk(name: "StoreKit.framework", kind: .framework, isOptional: true),
                                        .sdk(name: "AppKit.framework", kind: .framework, isOptional: false),
                                        .sdk(name: "libz.tbd", kind: .library, isOptional: false)])
        let listing = TuistFormulaEmitter.Listing(files: ["App/Sources/App.swift"], folders: [])
        var emitter = TuistFormulaEmitter(project: project([app]), build: build(sdk: "macosx"), listing: listing)
        let formula = try emitter.formula()

        XCTAssertTrue(formula.contains("CodeSigner("), formula)
        XCTAssertTrue(formula.contains("product 'App.app/' = signed_App().files"), formula)
        XCTAssertTrue(formula.contains("arguments: '-framework,AppKit,-weak_framework,StoreKit,-lz,-Xlinker,-dead_strip'"), formula)
        XCTAssertTrue(formula.contains("'Contents/MacOS/App':"), formula)
    }

    func test_aProjectWithNothingForTheSDKIsAnError() throws {
        var emitter = TuistFormulaEmitter(project: try helloTuist, build: build(sdk: "macosx"), listing: fixtureListing)
        XCTAssertThrowsError(try emitter.formula()) { error in
            XCTAssertEqual(error as? TuistFormulaEmitter.Failure, .noTargetForSDK(sdk: "macosx", targets: ["HelloTuist", "GreetingKit"]))
        }
    }

    // MARK: - The converter's waiting

    private func converter() throws -> TuistProjectConverter {
        try TuistProjectConverter(thisNode: NodeRecord(id: 1, kind: TuistProjectConverter.kind, name: nil,
                                                       properties: ["path": "input:/repo", "root": "input:/repo"],
                                                       scheduled: false, identity: nil))
    }

    func test_demandsTheManifestsLoaderFirst() throws {
        let output = try converter().process(input: ProcessInput(inputValues: [:]))

        let loader = try XCTUnwrap(output.inputWireSpecs[TuistProjectConverter.description]?["input:/repo/Project.swift"])
        let text = loader.asString(omitOutputPort: false)
        XCTAssertTrue(text.hasPrefix("TuistManifestLoader("))
        XCTAssertTrue(text.contains("StaticFile(path: 'input:/repo/Project.swift')"))
        XCTAssertTrue(text.contains("Folder(path: 'input:/repo/Dependencies/ProjectDescription').manifest"),
                      "ProjectDescription is built from the sources prepare copied")
        XCTAssertTrue(text.contains("ConfigFilter(prefix: 'host.swift'"), "built for the Mac under the host build's namespace")
        XCTAssertFalse(text.contains("tuist.description"), text)
        XCTAssertTrue(text.contains("linkage: 'dynamicLibrary'"))
        guard case .noValue(.pending) = output.outputValues[TuistProjectConverter.formulaOutput] else {
            return XCTFail("the formula waits for the description")
        }
    }

    func test_demandsTheGlobsFoldersOnceTheDescriptionHasArrivedThenWritesTheFormula() throws {
        let description: [String: NodeValue] = ["input:/repo/Project.swift": .value(try helloTuist.canonicalJSON().intern())]
        let waiting = try converter().process(input: ProcessInput(inputValues: [TuistProjectConverter.description: description]))

        XCTAssertEqual(waiting.inputWireSpecs[TuistProjectConverter.folders]?.keys.sorted(),
                       ["input:/repo/App/Resources", "input:/repo/App/Sources", "input:/repo/GreetingKit/Sources"])
        guard case .noValue(.pending) = waiting.outputValues[TuistProjectConverter.formulaOutput] else {
            return XCTFail("the formula waits for the folders")
        }

        let trees = try treeValues(listings: [
            "input:/repo/App/Resources": (["greeting.txt"], ["Assets.xcassets", "en.lproj"]),
            "input:/repo/App/Resources/Assets.xcassets": (["Contents.json"], []),
            "input:/repo/App/Resources/en.lproj": (["Localizable.strings"], []),
            "input:/repo/App/Sources": (["HelloTuistApp.swift"], []),
            "input:/repo/GreetingKit/Sources": (["Greeting.swift"], []),
        ])
        let done = try converter().process(input: ProcessInput(inputValues: [TuistProjectConverter.description: description,
                                                                             TuistProjectConverter.folders: trees]))
        guard case .value(let hash) = done.outputValues[TuistProjectConverter.formulaOutput] else {
            return XCTFail("no formula: \(String(describing: done.outputValues[TuistProjectConverter.formulaOutput]))")
        }
        let formula = try hash.resolveAsString()
        XCTAssertTrue(formula.contains("'App/Sources/HelloTuistApp.swift': StaticFile(path: 'input:/repo/App/Sources/HelloTuistApp.swift').output"))
        XCTAssertTrue(formula.contains("product 'HelloTuist.app/en.lproj/Localizable.strings'"))
    }

    func test_aConfigurationTheProjectDoesNotHaveIsAnError() throws {
        let node = try TuistProjectConverter(thisNode: NodeRecord(id: 1, kind: TuistProjectConverter.kind, name: nil,
                                                                  properties: ["path": "input:/repo", "configuration": "Beta"],
                                                                  scheduled: false, identity: nil))
        let description: [String: NodeValue] = ["input:/repo/Project.swift": .value(try helloTuist.canonicalJSON().intern())]
        let output = try node.process(input: ProcessInput(inputValues: [TuistProjectConverter.description: description]))

        guard case .noValue(.error) = output.outputValues[TuistProjectConverter.formulaOutput] else {
            return XCTFail("expected an error naming the configurations there are")
        }
    }
}
