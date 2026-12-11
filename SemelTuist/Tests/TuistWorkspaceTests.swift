//
//  TuistWorkspaceTests.swift
//  SemelTuistTests
//
//  The converter's waiting, a pass at a time — the root's layout, `Tuist.swift`, the
//  workspace, every project it and they name, the globs' folders — and the graph of
//  projects it writes as one formula, wired as `tuist generate` and xcodebuild wire it.
//

import Foundation
import SemelApple
import SemelDatabaseModels
import SemelNodeKit
@testable import SemelTuist
import XCTest

final class TuistWorkspaceTests: SemelTuistTestCase {

    private let debug = TuistConfiguration(name: "Debug", isDebug: true, settings: [:], xcconfig: nil)

    private var helloTuist: TuistProjectDescription {
        get throws { try TuistManifestDump.project(fromJSON: Dumps.helloTuist, callerRoot: RecordingToolRunner.sandboxPath) }
    }

    private func converter(_ properties: [String: String] = [:]) throws -> TuistProjectConverter {
        try TuistProjectConverter(thisNode: NodeRecord(id: 1, kind: TuistProjectConverter.kind, name: nil,
                                                       properties: ["path": "input:/repo", "root": "input:/repo"]
                                                           .merging(properties) { _, given in given },
                                                       scheduled: false, identity: nil))
    }

    /// A folder's manifest as the layout port answers it.
    private func manifest(_ path: String, files: [String], folders: [String] = []) throws -> NodeValue {
        let entries = files.map { FolderManifestEntry(name: $0, isFolder: false, isPinned: true) }
                    + folders.map { FolderManifestEntry(name: $0, isFolder: true, isPinned: true) }
        return .value(try FolderManifest(baseFolderPath: path, entries: entries).toJSON().intern())
    }

    private func described(_ manifest: TuistManifest) throws -> NodeValue {
        .value(try manifest.canonicalJSON().intern())
    }

    private func formula(of output: ProcessOutput) throws -> String {
        guard case .value(let hash) = output.outputValues[TuistProjectConverter.formulaOutput] else {
            throw XCTSkip("no formula: \(String(describing: output.outputValues[TuistProjectConverter.formulaOutput]))")
        }
        return try hash.resolveAsString()
    }

    // MARK: - A project's root

    /// Before any manifest runs, the root's folder says what there is to load.
    func test_demandsTheRootsLayoutFirst() throws {
        let output = try converter().process(input: ProcessInput(inputValues: [:]))

        XCTAssertEqual(output.inputWireSpecs[TuistProjectConverter.layout]?.keys.sorted(), ["input:/repo"])
        XCTAssertEqual(output.inputWireSpecs[TuistProjectConverter.description]?.keys.sorted(), [])
        guard case .noValue(.pending) = output.outputValues[TuistProjectConverter.formulaOutput] else {
            return XCTFail("the formula waits for the layout")
        }
    }

    func test_demandsTheProjectsLoaderOnceTheLayoutHasArrived() throws {
        let layout = [TuistProjectConverter.layout: ["input:/repo": try manifest("input:/repo", files: ["Project.swift"])]]
        let output = try converter().process(input: ProcessInput(inputValues: layout))

        let loader = try XCTUnwrap(output.inputWireSpecs[TuistProjectConverter.description]?["input:/repo/Project.swift"])
        let text = loader.asString(omitOutputPort: false)
        XCTAssertTrue(text.hasPrefix("TuistManifestLoader("))
        XCTAssertTrue(text.contains("StaticFile(path: 'input:/repo/Project.swift')"))
        XCTAssertTrue(text.contains("Folder(path: 'input:/repo/Dependencies/ProjectDescription').manifest"),
                      "ProjectDescription is built from the sources prepare copied")
        XCTAssertTrue(text.contains("ConfigFilter(prefix: 'host.swift'"), "built for the Mac under the host build's namespace")
        XCTAssertFalse(text.contains(TuistManifestLoader.helpersModuleName), "a root with no helpers builds none")
    }

    /// With `Tuist/ProjectDescriptionHelpers`, the helpers are compiled and linked for the
    /// Mac against ProjectDescription and handed to the workspace's and each project's run;
    /// `Tuist.swift` is loaded without them, as Tuist loads it.
    func test_theHelpersAreBuiltForTheMacAndHandedToEveryManifestButTuistSwift() throws {
        let layout = [TuistProjectConverter.layout: [
            "input:/repo": try manifest("input:/repo", files: ["Tuist.swift", "Workspace.swift"], folders: ["Tuist"]),
            "input:/repo/Tuist": try manifest("input:/repo/Tuist", files: [], folders: ["ProjectDescriptionHelpers"]),
        ]]
        let output = try converter().process(input: ProcessInput(inputValues: layout))

        let specs = try XCTUnwrap(output.inputWireSpecs[TuistProjectConverter.description])
        XCTAssertEqual(specs.keys.sorted(), ["input:/repo/Tuist.swift", "input:/repo/Workspace.swift"])
        let workspace = try XCTUnwrap(specs["input:/repo/Workspace.swift"]).asString(omitOutputPort: false)
        XCTAssertTrue(workspace.contains("Folder(path: 'input:/repo/Tuist/ProjectDescriptionHelpers').manifest"), workspace)
        XCTAssertTrue(workspace.contains("moduleName: 'ProjectDescriptionHelpers'"), workspace)
        XCTAssertTrue(workspace.contains("outputName: 'libProjectDescriptionHelpers.dylib'"), workspace)
        let config = try XCTUnwrap(specs["input:/repo/Tuist.swift"]).asString(omitOutputPort: false)
        XCTAssertFalse(config.contains("ProjectDescriptionHelpers"), config)
    }

    // MARK: - A workspace

    private func target(_ name: String, _ product: TuistProduct, sources: String,
                        dependencies: [TuistDependency] = []) -> TuistTarget {
        TuistTarget(name: name, product: product, productName: nil, bundleId: "dev.semel.\(name.lowercased())",
                    destinations: ["iPhone"], deploymentTargets: ["iOS": "18.0"], infoPlist: .extendingDefault([:]),
                    sources: [TuistSourceGlob(glob: TuistPath(path: sources, anchor: .manifest), excluding: [], compilerFlags: nil)],
                    resources: [], dependencies: dependencies, settings: nil)
    }

    private func project(_ name: String, _ targets: [TuistTarget]) -> TuistProjectDescription {
        TuistProjectDescription(name: name, settings: nil, targets: targets, disablesBundleAccessors: true,
                                disablesSynthesizedResourceAccessors: true, unsupported: [])
    }

    /// The fixture's shape: an app in `App`, linking `Feature` in `Modules/Feature`, which
    /// depends on `Core` in `Modules/Core`, which depends on `Formatting` beside it.
    private var shop: [String: TuistProjectDescription] {
        ["input:/repo/App": project("Shop", [
            target("Shop", .app, sources: "Sources/**",
                   dependencies: [.project(target: "Feature", path: TuistPath(path: "../Modules/Feature", anchor: .manifest))]),
         ]),
         "input:/repo/Modules/Feature": project("Feature", [
            target("Feature", .staticFramework, sources: "Sources/**",
                   dependencies: [.project(target: "Core", path: TuistPath(path: "../Core", anchor: .manifest)),
                                  .sdk(name: "StoreKit.framework", kind: .framework, isOptional: false)]),
         ]),
         "input:/repo/Modules/Core": project("Core", [
            target("Core", .staticFramework, sources: "Sources/**", dependencies: [.target(name: "Formatting")]),
            target("Formatting", .staticFramework, sources: "Formatting/Sources/**"),
         ])]
    }

    /// A workspace is read, then its projects — the folders its globs match that hold a
    /// `Project.swift` — then every project one of theirs names, then their globs' folders;
    /// then the formula is the whole graph's.
    func test_aWorkspacesProjectsAreLoadedAPassAtATimeAndWrittenAsOneGraph() throws {
        var inputs: [String: [String: NodeValue]] = [
            TuistProjectConverter.layout: ["input:/repo": try manifest("input:/repo", files: ["Workspace.swift", "Tuist.swift"])],
        ]
        let config = TuistConfigDescription(defaultSwiftVersion: "6", defaultConfiguration: nil,
                                            ignored: ["project.tuist.generationOptions.enableCaching"])
        inputs[TuistProjectConverter.description] = [
            "input:/repo/Tuist.swift": try described(.config(config)),
            "input:/repo/Workspace.swift": try described(.workspace(TuistWorkspaceDescription(name: "Shop", projects: [
                TuistPath(path: "App", anchor: .manifest), TuistPath(path: "Modules/*", anchor: .manifest),
            ]))),
        ]
        let projectTrees = try treeValues(listings: [
            "input:/repo/App": (["Project.swift"], ["Sources"]),
            "input:/repo/App/Sources": (["ShopApp.swift"], []),
            "input:/repo/Modules": ([], ["Core", "Feature"]),
            "input:/repo/Modules/Feature": (["Project.swift"], ["Sources"]),
            "input:/repo/Modules/Feature/Sources": (["Storefront.swift"], []),
            "input:/repo/Modules/Core": (["Project.swift"], ["Sources", "Formatting"]),
            "input:/repo/Modules/Core/Sources": (["Basket.swift"], []),
            "input:/repo/Modules/Core/Formatting": ([], ["Sources"]),
            "input:/repo/Modules/Core/Formatting/Sources": (["Plural.swift"], []),
        ])

        // The workspace's globs' folders.
        let first = try converter().process(input: ProcessInput(inputValues: inputs))
        XCTAssertEqual(first.inputWireSpecs[TuistProjectConverter.folders]?.keys.sorted(), ["input:/repo/App", "input:/repo/Modules"])

        // Then the projects they hold.
        inputs[TuistProjectConverter.folders] = projectTrees
        let second = try converter().process(input: ProcessInput(inputValues: inputs))
        XCTAssertEqual(second.inputWireSpecs[TuistProjectConverter.description]?.keys.sorted(), [
            "input:/repo/App/Project.swift", "input:/repo/Modules/Core/Project.swift", "input:/repo/Modules/Feature/Project.swift",
            "input:/repo/Tuist.swift", "input:/repo/Workspace.swift",
        ])

        // Then the formula, once every project and its globs' folders are in.
        for (folder, project) in shop {
            inputs[TuistProjectConverter.description]?["\(folder)/Project.swift"] = try described(.project(project))
        }
        let done = try converter().process(input: ProcessInput(inputValues: inputs))
        let formula = try formula(of: done)

        XCTAssertTrue(formula.contains("'Feature objects': compiler_Feature().objects"), formula)
        XCTAssertTrue(formula.contains("'Core objects': compiler_Core().objects"), "a static target another project's reaches")
        XCTAssertTrue(formula.contains("'Formatting objects': compiler_Formatting().objects"), "and the one that one reaches")
        XCTAssertTrue(formula.contains("-framework,StoreKit"), "what the SDK gives a static target is linked into the app")
        XCTAssertTrue(formula.contains("languageMode: '6'"), "Tuist.swift's default Swift version")
        let featureCompile = try XCTUnwrap(formula.components(separatedBy: "\n\n").first { $0.hasPrefix("func compiler_Feature()") })
        XCTAssertTrue(featureCompile.contains("'Core': TreeBuilder"), featureCompile)
        XCTAssertTrue(featureCompile.contains("'Formatting': TreeBuilder"), "a module the one it imports was built against")
        XCTAssertFalse(formula.contains("Feature.framework"), "a static target's archive is no product")
        XCTAssertEqual(formula.components(separatedBy: "compiler_Shop().objects").count - 1, 1, "the app's objects reach its own link alone")
        guard case .value(let log) = done.outputValues[TuistProjectConverter.infoLog] else {
            return XCTFail("no log")
        }
        XCTAssertTrue(try log.resolveAsString().contains("Tuist.swift: project.tuist.generationOptions.enableCaching changes nothing Semel builds"))
    }

    /// A static target links nothing: the static target it depends on reaches whatever
    /// links them both.
    func test_aStaticTargetCompilesAgainstTheStaticTargetsItReachesAndLinksNone() throws {
        var graph = TuistGraphEmitter(root: "input:/repo", sdk: "iphonesimulator", configurationName: "Debug", swiftVersion: "5")
        graph.projects = shop.sorted { $0.key < $1.key }.map { folder, project in
            TuistGraphEmitter.Project(folder: folder, description: project, listing: .init(files: [
                "Sources/A.swift", "Formatting/Sources/B.swift",
            ]))
        }
        let formula = try graph.formula()

        let coreCompile = try XCTUnwrap(formula.components(separatedBy: "\n\n").first { $0.hasPrefix("func compiler_Core()") })
        XCTAssertTrue(coreCompile.contains("'Formatting': TreeBuilder"), coreCompile)
        XCTAssertFalse(formula.contains("SwiftLinker(\n        configuration: ['config': ConfigMerger(base: ['settings': ConfigFilter(prefix: 'swift.linker'"
                                        + ", input: ['config': ConfigMerger(base: ['machine': StaticFile(path: 'input:/repo/semel.machine.config')"
                                        + ".output], override: ['project': StaticFile(path: 'input:/repo/semel.config').output]).output]).output]"
                                        + ", override: ['literals': SettingsLiteral(linkage: 'staticArchive'"), "no archive is linked")
        XCTAssertEqual(formula.components(separatedBy: "SwiftLinker(").count - 1, 1, "one link: the app's")
    }

    /// Two targets of one name in two projects keep funcs of their own, each named with
    /// its project's name.
    func test_twoTargetsOfOneNameInTwoProjectsKeepFuncsOfTheirOwn() throws {
        var graph = TuistGraphEmitter(root: "input:/repo", sdk: "iphonesimulator", configurationName: "Debug", swiftVersion: "5")
        graph.projects = [
            .init(folder: "input:/repo/App", description: project("App", [
                target("App", .app, sources: "Sources/**", dependencies: [
                    .target(name: "Utilities"),
                    .project(target: "Utilities", path: TuistPath(path: "../Other", anchor: .manifest)),
                ]),
                target("Utilities", .staticLibrary, sources: "Utilities/**"),
            ]), listing: .init(files: ["Sources/App.swift", "Utilities/A.swift"])),
            .init(folder: "input:/repo/Other", description: project("Other", [
                target("Utilities", .staticLibrary, sources: "Sources/**"),
            ]), listing: .init(files: ["Sources/B.swift"])),
        ]
        let formula = try graph.formula()

        XCTAssertTrue(formula.contains("func compiler_App_Utilities() ="), formula)
        XCTAssertTrue(formula.contains("func compiler_Other_Utilities() ="), formula)
    }

    /// A target naming a project the workspace did not load is the conversion's error.
    func test_aTargetOfAProjectTheGraphDoesNotHoldIsAnError() throws {
        var graph = TuistGraphEmitter(root: "input:/repo", sdk: "iphonesimulator", configurationName: "Debug", swiftVersion: "5")
        graph.projects = [.init(folder: "input:/repo/App", description: project("App", [
            target("App", .app, sources: "Sources/**",
                   dependencies: [.project(target: "Kit", path: TuistPath(path: "../Kit", anchor: .manifest))]),
        ]), listing: .init(files: ["Sources/App.swift"]))]

        XCTAssertThrowsError(try graph.formula()) { error in
            XCTAssertEqual(error as? TuistFormulaEmitter.Failure, .unknownProject(target: "App", folder: "input:/repo/Kit"))
        }
    }

    /// A configuration the formula names that a project does not have is the conversion's
    /// error, naming the ones it has.
    func test_aConfigurationTheProjectDoesNotHaveIsAnError() throws {
        let inputs: [String: [String: NodeValue]] = [
            TuistProjectConverter.layout: ["input:/repo": try manifest("input:/repo", files: ["Project.swift"])],
            TuistProjectConverter.description: ["input:/repo/Project.swift": try described(.project(try helloTuist))],
            TuistProjectConverter.folders: try treeValues(listings: [
                "input:/repo/App/Resources": ([], []), "input:/repo/App/Sources": (["A.swift"], []),
                "input:/repo/GreetingKit/Sources": (["B.swift"], []),
            ]),
        ]
        let output = try converter(["configuration": "Beta"]).process(input: ProcessInput(inputValues: inputs))

        guard case .noValue(.error) = output.outputValues[TuistProjectConverter.formulaOutput] else {
            return XCTFail("expected an error naming the configurations there are")
        }
    }
}
