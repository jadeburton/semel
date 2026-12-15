//
//  AppleTargetEmitterTests.swift
//  SemelAppleTests
//
//  The Apple target layer from a front end's side: a target described as values — the
//  way SemelTuist describes a manifest's — in, formula text out. The Xcode converter's
//  formulas through the layer are `XcodeFormulaEmitterTests`'.
//

@testable import SemelApple
import SemelNodeKit
import XCTest

final class AppleTargetEmitterTests: SemelAppleTestCase {

    private let emitter = AppleTargetEmitter(build: .init(root: "input:/repo", configuration: "Debug", sdk: "iphonesimulator", explicitModules: false))

    private func settings(_ product: AppleTarget.Product, name: String) -> XcodeBuildSettings {
        XcodeBuildSettings.evaluated(levels: [["IPHONEOS_DEPLOYMENT_TARGET": "18.0", "PRODUCT_BUNDLE_IDENTIFIER": "dev.semel.\(name)"],
                                              ["TARGET_NAME": name]],
                                     product: product, developmentLanguage: "en", sdk: "iphonesimulator", configuration: "Debug")
    }

    private var kit: AppleTarget {
        var kit = AppleTarget(name: "Kit", product: .staticFramework, productFileName: "Kit.framework", projectFolder: "input:/repo",
                              settings: settings(.staticFramework, name: "Kit"))
        kit.swiftSources = [.init(key: "Kit/Kit.swift", path: "input:/repo/Kit/Kit.swift")]
        return kit
    }

    private var app: AppleTarget {
        var app = AppleTarget(name: "App", product: .application, productFileName: "App.app", projectFolder: "input:/repo",
                              settings: settings(.application, name: "App"))
        app.swiftSources = [.init(key: "App/App.swift", path: "input:/repo/App/App.swift")]
        app.staticDependencies = [.init(functionStem: "Kit", moduleName: "Kit")]
        return app
    }

    /// Settings a front end evaluates from levels of its own are Xcode's: its defaults and
    /// what it sets for the kind of target beneath them, conditions applied.
    func test_settingsFromAFrontEndsLevelsAreEvaluatedAsXcodeEvaluatesAProjects() {
        let evaluated = XcodeBuildSettings.evaluated(levels: [["OTHER": "a", "OTHER[sdk=iphonesimulator*]": "b"], ["TARGET_NAME": "My-App"]],
                                                     product: .application, developmentLanguage: "fr",
                                                     sdk: "iphonesimulator", configuration: "Debug")
        XCTAssertEqual(evaluated["OTHER"], "b", "a condition the build meets wins")
        XCTAssertEqual(evaluated["PRODUCT_MODULE_NAME"], "My_App")
        XCTAssertEqual(evaluated["DEVELOPMENT_LANGUAGE"], "fr")
        XCTAssertEqual(evaluated["GENERATE_PKGINFO_FILE"], "YES")
        XCTAssertEqual(evaluated["SWIFT_VERSION"], "5", "Xcode's default")
        let library = XcodeBuildSettings.evaluated(levels: [], product: .staticLibrary, developmentLanguage: "en",
                                                   sdk: "iphonesimulator", configuration: "Debug")
        XCTAssertEqual(library["GENERATE_PKGINFO_FILE"], "NO")
    }

    /// An application compiles against its static dependencies' modules and links their
    /// objects in, flattened; the static target is its compile and no product (decision 5).
    func test_anApplicationLinksItsStaticDependenciesAndTheirArchiveIsNoProduct() throws {
        let formula = (try emitter.staticLibraryBlocks(for: kit) + emitter.applicationBlocks(.init(application: app)))
            .joined(separator: "\n\n")

        XCTAssertTrue(formula.contains("func compiler_Kit() =\n    SwiftCompiler("), formula)
        XCTAssertTrue(formula.contains("'Kit': TreeBuilder(input: ['Kit.swiftmodule': compiler_Kit().swiftmodule]).files"), formula)
        XCTAssertTrue(formula.contains("'Kit objects': compiler_Kit().objects"), formula)
        XCTAssertFalse(formula.contains("Kit.framework"), "no product names the static framework")
        let kitCompile = try XCTUnwrap(formula.components(separatedBy: "\n\n").first { $0.hasPrefix("func compiler_Kit()") })
        XCTAssertFalse(kitCompile.contains("emitsModule"), "a static target's module is what its importers compile against")
        XCTAssertTrue(formula.contains("product 'App.app/App' =\n    SwiftLinker("), formula)
        XCTAssertTrue(formula.contains("product 'App.app/PkgInfo' = infoPlist_App().pkgInfo"), formula)
    }

    /// A front end's own plist entries — what Tuist generates — lie beneath the keys Xcode's
    /// processing adds for the platform, as Xcode processes a generated file.
    func test_aFrontEndsPlistEntriesLieBeneathWhatXcodesProcessingAdds() throws {
        var target = app
        target.infoPlistEntries = ["CFBundleDisplayName": .string("Shown"), "MinimumOSVersion": .string("1.0"),
                                   "UIDeviceFamily": .array([.integer(1)])]
        let formula = try emitter.applicationBlocks(.init(application: target)).joined(separator: "\n\n")

        XCTAssertTrue(formula.contains("\"CFBundleDisplayName\":\"Shown\""), formula)
        XCTAssertTrue(formula.contains("\"MinimumOSVersion\":\"18.0\""), "the deployment target, as Xcode writes it")
        XCTAssertTrue(formula.contains("\"UIDeviceFamily\":[1,2]"), "the families the settings name")
        XCTAssertFalse(formula.contains("base: ['base'"), "no file of the project's: the entries are the plist")
    }

    /// An SDK framework a front end marks optional is linked weakly, after the strong ones.
    func test_anOptionalSDKFrameworkIsLinkedWeakly() throws {
        var target = app
        target.sdkFrameworks = ["UIKit"]
        target.weakSDKFrameworks = ["StoreKit"]
        target.sdkLibraries = ["z"]
        let formula = try emitter.applicationBlocks(.init(application: target)).joined(separator: "\n\n")

        XCTAssertTrue(formula.contains("arguments: '-framework,UIKit,-weak_framework,StoreKit,-lz,-Xlinker,-dead_strip'"), formula)
    }
}
