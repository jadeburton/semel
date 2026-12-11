//
//  TestSupport.swift
//  SemelTuistTests
//
//  The isolation the other toolchain packages' tests use: the process-globals a node can
//  reach, swapped per test, and a tool runner that records what it was asked and answers
//  with what a test gives it.
//

import Foundation
import SemelNodeKit
@testable import SemelTuist
import XCTest

class SemelTuistTestCase: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared      = DataObjectStore(storeRoot: Self.temporaryStoreRoot())
        ToolRunnerRegistry.instance = ToolRunnerRegistry()
        try TypeRegistry.register(types: [FolderManifest.self, FolderSubtreeManifest.self, TreeManifest.self, ErrorDocument.self])
        try SemelTuist.register()
    }

    private static func temporaryStoreRoot() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-tuist-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// The trees a `Folder` publishes on `subtreeManifest`, one per path of `listings`,
    /// folded from what each folder holds: `files` and `folders` by full path.
    func treeValues(listings: [String: (files: [String], folders: [String])]) throws -> [String: NodeValue] {
        var entries: [String: [FolderManifestEntry]] = [:]
        for (path, listing) in listings {
            entries[path] = listing.files.map { FolderManifestEntry(name: $0, isFolder: false, isPinned: true) }
                          + listing.folders.map { FolderManifestEntry(name: $0, isFolder: true, isPinned: true) }
        }
        var trees: [String: NodeValue] = [:]
        for path in listings.keys {
            trees[path] = .value(try FolderSubtreeManifest.folding(at: path, listings: entries).toJSON().intern())
        }
        return trees
    }
}

/// A tool that runs nothing: it records each invocation and prints what the test says.
final class RecordingToolRunner: ToolRunner {
    struct Invocation {
        let arguments: [String]
        let environment: [String: String]
        let inputFileNames: [String]
    }

    private(set) var invocations: [Invocation] = []
    var standardOutput = ""
    var standardError = ""
    var exitCode: Int32 = 0
    static let sandboxPath = "/private/tmp/recording-tool-sandbox"

    func execute(arguments: [String],
                 environment: [String: String],
                 inputFiles: [FileNameAndContent],
                 expectedOutputFileNames: [String],
                 expectedOutputFolders: [String],
                 output: ToolOutput) throws -> ToolExecuteResult {
        invocations.append(.init(arguments: arguments, environment: environment, inputFileNames: inputFiles.map(\.filePath)))
        if !standardOutput.isEmpty {
            output.logMessage(standardOutput)
        }
        if !standardError.isEmpty {
            output.logError(standardError)
        }
        return ToolExecuteResult(exitCode: exitCode, resolvedSandboxPath: Self.sandboxPath)
    }
}

/// Manifests as ProjectDescription 4.219.0 prints them with `--tuist-dump`, captured from
/// real runs and cut to what the tests read.
enum Dumps {

    /// `EndToEnd/Fixtures/tuist/HelloTuist/Project.swift`, its keys in the order one run
    /// printed them.
    static let helloTuist = """
        {"options":{"disableBundleAccessors":false,"disableSynthesizedResourceAccessors":false,\
        "automaticSchemesOptions":{"enabled":{"codeCoverageEnabled":false,"testingOptions":0,\
        "targetSchemesGrouping":{"byNameSuffix":{"test":["Tests"],"run":["App","Demo"],"build":["Mocks"]}}}},\
        "disableShowEnvironmentVarsInScriptPhases":false,"textSettings":{}},\
        "targets":[\
        {"infoPlist":{"extendingDefault":{"with":{"CFBundleDisplayName":{"string":{"_0":"Hello Tuist"}},\
        "UILaunchScreen":{"dictionary":{"_0":{}}}}}},"launchArguments":[],"buildRules":[],"additionalHashingInputs":[],\
        "environmentVariables":{},"sources":{"globs":[{"glob":{"pathString":"App/Sources/**","type":"relativeToManifest"},\
        "excluding":[],"type":"alwaysPresent"}]},"resources":{"resources":[{"glob":{"excluding":[],\
        "pattern":{"type":"relativeToManifest","pathString":"App/Resources/**"},"tags":[]}}]},"scripts":[],\
        "mergeable":false,"metadata":{"tags":[]},"destinations":["iPad","iPhone","macWithiPadDesign"],\
        "deploymentTargets":{"iOS":"18.0"},"name":"HelloTuist","mergedBinaryType":{"disabled":{}},\
        "buildableFolders":[],"bundleId":"dev.semel.hellotuist","coreDataModels":[],\
        "dependencies":[{"target":{"name":"GreetingKit","status":"required"}}],"additionalFiles":[],"product":"app"},\
        {"infoPlist":{"extendingDefault":{"with":{}}},"launchArguments":[],"buildRules":[],"additionalHashingInputs":[],\
        "environmentVariables":{},"sources":{"globs":[{"glob":{"pathString":"GreetingKit/Sources/**","type":"relativeToManifest"},\
        "excluding":[],"type":"alwaysPresent"}]},"scripts":[],"mergeable":false,"metadata":{"tags":[]},\
        "destinations":["iPhone","macWithiPadDesign","iPad"],"deploymentTargets":{"iOS":"18.0"},"name":"GreetingKit",\
        "mergedBinaryType":{"disabled":{}},"buildableFolders":[],"bundleId":"dev.semel.greetingkit","coreDataModels":[],\
        "dependencies":[],"additionalFiles":[],"product":"staticFramework"}],\
        "packageDependencies":[],"schemes":[],"additionalFiles":[],"resourceSynthesizers":[],"name":"HelloTuist","packages":[]}
        """

    /// The same project as another run printed it: every object's keys in another order,
    /// and a target's destinations, a `Set` in ProjectDescription, in another order too.
    static var helloTuistReordered: String {
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(helloTuist.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: parsed, options: [.sortedKeys]) else {
            return helloTuist
        }
        return String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #"["iPad","iPhone","macWithiPadDesign"]"#, with: #"["macWithiPadDesign","iPhone","iPad"]"#)
    }

    /// A manifest using what milestone 1 does not build, beside what it does.
    static let rich = """
        {"name":"Rich","settings":{"base":{"A":{"string":{"_0":"1"}},"LIST":{"array":{"_0":["x","y"]}}},\
        "configurations":[{"name":{"rawValue":"Debug"},"settings":{"D":{"string":{"_0":"d"}}},"variant":"debug"},\
        {"name":{"rawValue":"Release"},"settings":{},"variant":"release",\
        "xcconfig":{"pathString":"r.xcconfig","type":"relativeToManifest"}}],\
        "defaultSettings":{"recommended":{"excluding":["Z","X"]}}},\
        "schemes":[],"packages":[{"remote":{"url":"https://example.com/p.git"}}],\
        "targets":[{"name":"App","product":"app","productName":"MyApp","bundleId":"dev.semel.app",\
        "destinations":["iPhone"],"deploymentTargets":{"iOS":"17.0"},\
        "infoPlist":{"file":{"path":{"pathString":"Info.plist","type":"relativeToManifest"}}},\
        "sources":{"globs":[{"glob":{"pathString":"Sources/**","type":"relativeToManifest"},\
        "excluding":[{"pathString":"Sources/Skip/**","type":"relativeToManifest"}],"compilerFlags":"-DX","type":"alwaysPresent"},\
        {"glob":{"pathString":"Shared/*.swift","type":"relativeToCurrentFile",\
        "callerPath":"/private/tmp/recording-tool-sandbox/input:/repo/Tuist/ProjectDescriptionHelpers/Shared.swift"},\
        "excluding":[],"type":"alwaysPresent"}]},\
        "resources":{"resources":[{"folderReference":{"path":{"pathString":"Folder","type":"relativeToManifest"},"tags":[]}},\
        {"glob":{"pattern":{"pathString":"Res/**","type":"relativeToRoot"},"excluding":[],"tags":["onDemand"]}}]},\
        "dependencies":[{"target":{"name":"Kit","status":"required"}},{"sdk":{"name":"UIKit","type":"framework","status":"optional"}},\
        {"external":{"name":"Alamofire"}}],\
        "settings":{"base":{"SWIFT_VERSION":{"string":{"_0":"6.0"}}},"configurations":[],"defaultSettings":{"essential":{"excluding":[]}}},\
        "scripts":[{"name":"Lint"}],"mergeable":false,"mergedBinaryType":{"disabled":{}}},\
        {"name":"Kit","product":"static_library","bundleId":"k","destinations":["iPhone"],\
        "infoPlist":{"dictionary":{"_0":{"K":{"boolean":{"_0":true}},"N":{"integer":{"_0":3}}}}},\
        "dependencies":[]}]}
        """

    /// `Workspace(name: "Shop", projects: ["App", "Modules/*"])`, as one run printed it.
    static let workspace = """
        {"generationOptions":{"derivedDataPath":{"default":{}},"enableAutomaticXcodeSchemes":false,"autogeneratedWorkspa\
        ceSchemes":{"enabled":{"testingOptions":0,"codeCoverageMode":{"disabled":{}}}},"renderMarkdownReadme":false},"sc\
        hemes":[],"name":"Shop","additionalFiles":[],"projects":[{"type":"relativeToManifest","pathString":"App"},{"type\
        ":"relativeToManifest","pathString":"Modules/*"}]}
        """

    /// A `Tuist.swift` with caching on, Swift 6 the default language mode and a manifest
    /// variable pattern, as one run printed it.
    static let tuistConfig = """
        {"url":"https://tuist.dev","xcodeCache":{"upload":true},"network":{"proxy":true},"project":{"tuist":{"cacheOptio\
        ns":{"storages":[{"local":{}},{"remote":{}}],"profiles":{"defaultProfile":{"onlyExternal":{}},"profileByName":{}\
        },"keepSourceTargets":false},"installOptions":{"passthroughSwiftPackageManagerArguments":[],"packageManifestEnvi\
        ronment":{"usesAutomaticProviderDefaults":true,"excludedVariablePatterns":[],"includedVariablePatterns":[]}},"pl\
        ugins":[],"generationOptions":{"staticSideEffectsWarningTargets":{"all":{}},"disableSandbox":true,"enableCaching\
        ":true,"defaultSwiftVersion":"6","registryEnabled":false,"manifestEnvironment":["X_*"],"disablePackageVersionLoc\
        king":false,"enforceExplicitDependencies":false,"projectFormat":"pbxproj","warningsAsErrors":{"none":{}},"resolv\
        eDependenciesWithSystemScm":false,"coverage":{"enabled":false,"prefixMapping":false},"optionalAuthentication":fa\
        lse,"testInsightsDisabled":false,"onOutdatedDependencies":"warn","additionalPackageResolutionArguments":[],"buil\
        dInsightsDisabled":false,"includeGenerateScheme":true},"compatibleXcodeVersions":{"all":{}}}},"inspectOptions":{\
        "redundantDependencies":{"ignoreTagsMatching":[]}},"testInsights":{"coverage":{"upload":false}}}
        """

    /// A static framework depending on a target of the project in `../Core` and on one of
    /// its own, as one run printed it.
    static let feature = """
        {"packages":[],"name":"Feature","additionalFiles":[],"resourceSynthesizers":[{"parserOptions":{},"extensions":["\
        strings","stringsdict"],"parser":"strings","templateType":{"defaultTemplate":{"resourceName":"Strings"}}},{"pars\
        erOptions":{},"extensions":["xcassets"],"parser":"assets","templateType":{"defaultTemplate":{"resourceName":"Ass\
        ets"}}},{"parserOptions":{},"extensions":["plist"],"parser":"plists","templateType":{"defaultTemplate":{"resourc\
        eName":"Plists"}}},{"parserOptions":{},"extensions":["otf","ttf","woff","ttc"],"parser":"fonts","templateType":{\
        "defaultTemplate":{"resourceName":"Fonts"}}}],"schemes":[],"packageDependencies":[],"targets":[{"scripts":[],"en\
        vironmentVariables":{},"infoPlist":{"extendingDefault":{"with":{}}},"destinations":["iPhone","macWithiPadDesign"\
        ,"iPad"],"additionalHashingInputs":[],"buildRules":[],"mergedBinaryType":{"disabled":{}},"mergeable":false,"laun\
        chArguments":[],"bundleId":"f","name":"Feature","sources":{"globs":[{"glob":{"type":"relativeToManifest","pathSt\
        ring":"Sources/**"},"type":"alwaysPresent","excluding":[]}]},"coreDataModels":[],"metadata":{"tags":[]},"buildab\
        leFolders":[],"product":"staticFramework","dependencies":[{"project":{"target":"Core","status":"required","path"\
        :{"type":"relativeToManifest","pathString":"../Core"}}},{"target":{"name":"Local","status":"required"}}],"deploy\
        mentTargets":{"iOS":"18.0"},"additionalFiles":[]}],"options":{"disableShowEnvironmentVarsInScriptPhases":false,"\
        disableBundleAccessors":false,"disableSynthesizedResourceAccessors":false,"automaticSchemesOptions":{"enabled":{\
        "targetSchemesGrouping":{"byNameSuffix":{"build":["Testing","Mocks","Interface","Implementation"],"test":["UITes\
        ts","IntegrationTests","SnapshotTests","Tests"],"run":["Demo","Example","App"]}},"codeCoverageEnabled":false,"te\
        stingOptions":0}},"textSettings":{}}}
        """
}
