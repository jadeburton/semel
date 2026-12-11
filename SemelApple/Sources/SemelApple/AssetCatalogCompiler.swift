//
//  AssetCatalogCompiler.swift
//  SemelApple
//
//  Runs `actool` over one or more asset catalogs — `.xcassets`, and the `.icon` folders
//  Icon Composer writes — for a platform. What comes out is decided by the catalogs: an
//  `Assets.car`, and one PNG per app-icon size the platform wants, so the result is a
//  tree, not a file. The partial Info.plist actool writes (the icon keys) is a value of
//  its own, for `InfoPlistBuilder` to merge, and so is the Swift a second run writes for
//  the catalogs' colors and images when the target asks for it (`AssetSymbolSettings`).
//
//  actool is not a function of its inputs, so the `Assets.car` in the tree is not the file
//  it wrote but that file's canonical form, checked by `assetutil` to read as the same
//  catalog (`AssetCatalogCanonicaliser`, `AssetCatalogGuard`, B-89). Nor does actool draw a
//  vector image the same way every time, which no canonical form undoes, so the catalog is
//  compiled until the compiles agree, rendition by rendition (`compileUntilAgreed`,
//  `AssetCatalogAgreement`).

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - Configuration

struct AssetCatalogCompilerConfiguration {
    let toolDescriptor: ToolDescriptor
    /// As `actool --platform` names it: `iphonesimulator`, `iphoneos`, `macosx`.
    let platform: String
    /// `18.0`: what decides which icon sizes and image variants are compiled.
    let minimumDeploymentTarget: String
    /// `iphone`, `ipad`, `mac`; one `--target-device` each.
    let targetDevices: [String]
    /// The app icon set to compile and to name in the partial Info.plist, if any. A
    /// formula literal rather than a config setting: it says what the product *is*.
    let appIcon: String?
    /// The color set the app's controls take as their accent, and the one a widget is drawn
    /// over: Xcode's `ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME` and
    /// `…_WIDGET_BACKGROUND_COLOR_NAME`, which actool checks against the catalogs and names
    /// in the partial Info.plist (`NSAccentColorName`, `NSWidgetBackgroundColorName`).
    /// Literals, as `appIcon` is; a name no catalog has is actool's warning and no key.
    let accentColor: String?
    let widgetBackgroundColor: String?
    /// The `assetutil` that checks the canonical `Assets.car` reads as the one actool wrote
    /// (B-89): a fact about the machine, written by `semel-swift prepare`.
    let assetutilPath: String
    /// The Swift a second run writes for the catalogs' symbols, when the target's settings
    /// ask for it (B-77 item 10); formula literals, as `appIcon` is.
    let swiftAssetSymbols: AssetSymbolSettings?

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        platform = required.value("platform")
        minimumDeploymentTarget = required.value("minimumDeploymentTarget")
        let devices = required.value("targetDevices")
        assetutilPath = required.value("assetutilPath")
        try required.check()

        targetDevices = devices.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        appIcon = properties["appIcon"]
        accentColor = properties["accentColor"]
        widgetBackgroundColor = properties["widgetBackgroundColor"]
        swiftAssetSymbols = AssetSymbolSettings(literals: properties)
    }

    /// Pinned rather than derived from the type name: the derivation would make the
    /// domain `asset`, and every Apple platform node lives under `apple.`.
    static let settingNamespace = "apple.assetCatalogCompiler"

    static let machineSettingKeys: Set<String> = ["assetutilPath"]
}

// MARK: - Asset symbols (B-77 item 10)

/// What a target's settings ask actool to write for its catalogs' colors and images: the
/// Swift Xcode compiles as `GeneratedAssetSymbols.swift`, which declares
/// `ColorResource.amber` and, with the extensions, `Color.amber` and `NSColor.amber`.
///
/// Xcode writes it whenever `ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS` holds, which is
/// its default (`AssetCatalogCompiler.xcspec`), so every Xcode project with a catalog gets
/// one; the extensions are off unless `…_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS` turns them
/// on, as CodeEdit's settings do. The node writes it in a second actool run over the same
/// catalogs, as Xcode's `GenerateAssetSymbols` step does: given `--bundle-identifier`,
/// actool writes the Swift and compiles nothing. The text is a function of the catalogs and
/// these settings: checked on Xcode 26.6 over two runs with the colors made in opposite
/// orders, each symbol is written in order of its name and no path is in it, so it is
/// published as actool writes it — it is the `Assets.car` that wants putting in canonical
/// form (B-89), and when that fails neither is published.
struct AssetSymbolSettings: Equatable {
    /// `--bundle-identifier`, which Xcode passes: `ASSETCATALOG_COMPILER_BUNDLE_IDENTIFIER`,
    /// by default the target's bundle identifier.
    let bundleIdentifier: String
    /// Whether the symbols extend SwiftUI's, UIKit's and AppKit's own types as well.
    let generatesExtensions: Bool
    /// The frameworks extended, as the setting lists them. Passed as one argument: actool
    /// 26.6 honours one framework by itself and reads any longer list as all three, as the
    /// default `SwiftUI UIKit AppKit` is.
    let frameworks: String

    static let enabledLiteral    = "swiftAssetSymbols"
    static let bundleLiteral     = "assetSymbolBundleIdentifier"
    static let extensionsLiteral = "swiftAssetSymbolExtensions"
    static let frameworksLiteral = "assetSymbolFrameworks"

    init(bundleIdentifier: String, generatesExtensions: Bool, frameworks: String) {
        self.bundleIdentifier    = bundleIdentifier
        self.generatesExtensions = generatesExtensions
        self.frameworks          = frameworks
    }

    /// From a target's evaluated settings, with Xcode's defaults where it sets none; nil
    /// when the target turns symbols off.
    init?(settings: XcodeBuildSettings, bundleIdentifier: String) {
        guard Self.isYes(settings["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOLS"] ?? "YES") else {
            return nil
        }
        let frameworks = (settings["ASSETCATALOG_COMPILER_GENERATE_ASSET_SYMBOL_FRAMEWORKS"] ?? "SwiftUI UIKit AppKit")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.init(bundleIdentifier:    settings["ASSETCATALOG_COMPILER_BUNDLE_IDENTIFIER"] ?? bundleIdentifier,
                  generatesExtensions: Self.isYes(settings["ASSETCATALOG_COMPILER_GENERATE_SWIFT_ASSET_SYMBOL_EXTENSIONS"] ?? "NO"),
                  frameworks:          frameworks.isEmpty ? "SwiftUI UIKit AppKit" : frameworks)
    }

    /// From the literals `literals` wrote; nil when they do not ask for symbols.
    init?(literals properties: [String: String]) {
        guard properties[Self.enabledLiteral] == "YES", let bundleIdentifier = properties[Self.bundleLiteral] else {
            return nil
        }
        self.init(bundleIdentifier:    bundleIdentifier,
                  generatesExtensions: properties[Self.extensionsLiteral] == "YES",
                  frameworks:          properties[Self.frameworksLiteral] ?? "SwiftUI UIKit AppKit")
    }

    /// What the emitter writes for the asset catalog compiler.
    var literals: [String: String] {
        [Self.enabledLiteral:    "YES",
         Self.bundleLiteral:     bundleIdentifier,
         Self.extensionsLiteral: generatesExtensions ? "YES" : "NO",
         Self.frameworksLiteral: frameworks]
    }

    /// actool's arguments for the file it writes at `path`.
    func arguments(writingTo path: String) -> [String] {
        ["--bundle-identifier", bundleIdentifier,
         "--generate-swift-asset-symbol-extensions", generatesExtensions ? "YES" : "NO",
         "--generate-asset-symbol-framework-support", frameworks,
         "--generate-swift-asset-symbols", path]
    }

    private static func isYes(_ value: String) -> Bool {
        ["YES", "TRUE", "1"].contains(value.trimmingCharacters(in: .whitespaces).uppercased())
    }
}

// MARK: - Node

public struct AssetCatalogCompiler: Node {
    public static let kind: UInt = 29
    /// 2: `Assets.car` is published in canonical form (B-89).
    /// 3: a catalog's tree is asked for, where its folders were walked (B-135).
    /// 4: a second run writes the catalogs' Swift symbols when the literals ask, published
    /// on the new `swiftAssetSymbols` (B-77 item 10).
    /// 5: several wires on `configuration` are an error naming them, where one was taken
    /// (B-141).
    /// 6: a failure is published as an `ErrorDocument`, the typed value a client renders,
    /// where it was a sentence (B-145).
    /// 7: the operating system's build is in the key, since actool compiles through the
    /// system's CoreUI, and for a platform other than the Mac's the simulator runtimes
    /// installed for it, whose frameworks compile its catalogs (B-153).
    /// 8: the catalog is compiled until two compiles agree on a canonical tree, which is the
    /// one published; none of `maximumCompiles` agreeing is an error, `toolOutputVaries`.
    /// 9: the compiles agree rendition by rendition and on the partial Info.plist
    /// (`AssetCatalogAgreement`); none agreeing is `assetCatalogVaries`, naming every
    /// catalog by its full path and the first rendition that differed.
    /// 10: that rendition's differing fields carry each value the compiles gave them.
    public static let implementationVersion = 10

    // MARK: Ports

    static let configuration = "configuration"
    /// The catalog folders' manifests, one wire each; a formula wires them, so the port
    /// is static. Each is read to every file through its tree and `files`.
    static let catalogs = "catalogs"
    /// Each catalog's subtree manifest, keyed by the catalog's path (B-135): its every
    /// folder, on the pass after the first however deep an image set sits.
    static let catalogTrees = "catalogTrees"
    static let catalogFiles = "catalogFiles"
    /// The tree actool wrote: `Assets.car` and the icon PNGs.
    static let output = "files"
    static let partialInfoPlist = "partialInfoPlist"
    /// The Swift actool writes for the catalogs' colors and images (`AssetSymbolSettings`):
    /// empty when the literals ask for none.
    static let swiftAssetSymbols = "swiftAssetSymbols"
    static let infoLog = "infoLog"
    static let errorLog = "errorLog"

    static let outputFolder = "out"
    static let partialInfoPlistFile = "partial.plist"
    /// Xcode's name for the file, which a compiler keys it by.
    static let swiftAssetSymbolsFile = "GeneratedAssetSymbols.swift"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .optional(catalogs, .many), .dynamic(catalogTrees), .dynamic(catalogFiles)],
        outputPorts: [output, partialInfoPlist, swiftAssetSymbols, infoLog, errorLog]
    )

    // MARK: Processing

    /// The binary behind the tool version the configuration names: two builds of one
    /// version compile a catalog differently, and only a fingerprint of the binary tells
    /// them apart (B-17). And the system's build: actool hands the compile to ibtoold, which
    /// writes `Assets.car` through CoreUI, a framework of the system rather than of Xcode —
    /// for iOS, the simulator runtime's, so for a platform other than the Mac's the runtimes
    /// installed for it as well (B-153).
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        guard case .value(let hash)? = try input.onlyWire(onOptionalPort: Self.configuration)?.value else {
            return nil
        }
        let properties = [String: String](plainText: try hash.resolveAsString())
        let runtimes = SimulatorRuntimes.cacheKeyMaterial(family: properties["platform"].flatMap(SimulatorRuntimes.family(ofPlatformName:)))
        let lines = [appleToolCacheKeyMaterial(toolBinaryCacheKeyMaterial(configuration: properties)), runtimes].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let subject = errorSubject(input: input)
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try AssetCatalogCompilerConfiguration(properties: [String: String](plainText: configurationText))

        // Every folder under a catalog is read from the catalog's tree (B-135), every file
        // demanded as a wire. Until the trees and the files have all arrived the result
        // would be a catalog missing files, which actool would happily compile into a wrong
        // Assets.car.
        let catalogManifests = FolderTreeWalk.manifests(in: input, port: Self.catalogs)
        let trees            = FolderTreeWalk.trees(in: input, port: Self.catalogTrees)
        var treeSpecs: [String: GraphSpecNode] = [:]
        var allManifests: [String: FolderManifest] = [:]
        for catalog in catalogManifests.map(\.manifest) {
            treeSpecs[catalog.baseFolderPath] = .folderTree(at: catalog.baseFolderPath)
            guard let tree = trees[catalog.baseFolderPath] else {
                allManifests[catalog.baseFolderPath] = catalog
                continue
            }
            allManifests.merge(try tree.folderManifests(at: catalog.baseFolderPath)) { existing, _ in existing }
        }
        let fileSpecs = FolderTreeWalk.fileSpecs(of: allManifests.keys.sorted().compactMap { allManifests[$0] })
        let specs = [Self.catalogTrees: treeSpecs, Self.catalogFiles: fileSpecs]

        let arrivedFiles = Set((input.inputValues[Self.catalogFiles] ?? [:]).keys)
        guard Set(treeSpecs.keys).isSubset(of: Set(trees.keys)),
              Set(fileSpecs.keys).isSubset(of: arrivedFiles) else {
            return Self.pending(inputWireSpecs: specs)
        }

        // A catalog goes into the sandbox under its own name — `Assets.xcassets/...` — with
        // every file below it at the same relative path.
        let catalogRoots = catalogManifests.map { Path($0.manifest.baseFolderPath) }
        func sandboxPath(forFile fullPath: String) -> String {
            let path = Path(fullPath)
            for root in catalogRoots {
                if let relative = path.relative(to: root), let name = root.lastComponent {
                    return (Path(name) / relative).string
                }
            }
            return path.lastComponent ?? fullPath
        }
        let inputFiles = try FolderTreeWalk.files(in: input, port: Self.catalogFiles, relativeTo: sandboxPath(forFile:))

        // What both runs are given: the catalogs, for the platform.
        var common: [String] = catalogRoots.compactMap(\.lastComponent)
        common += ["--compile", Self.outputFolder]
        common += ["--platform", configuration.platform]
        common += ["--minimum-deployment-target", configuration.minimumDeploymentTarget]
        for device in configuration.targetDevices {
            common += ["--target-device", device]
        }
        var arguments = common
        if let appIcon = configuration.appIcon {
            arguments += ["--app-icon", appIcon]
        }
        if let accentColor = configuration.accentColor {
            arguments += ["--accent-color", accentColor]
        }
        if let widgetBackgroundColor = configuration.widgetBackgroundColor {
            arguments += ["--widget-background-color", widgetBackgroundColor]
        }
        arguments += ["--output-partial-info-plist", Self.partialInfoPlistFile]
        arguments += ["--output-format", "human-readable-text"]

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace:  AssetCatalogCompilerConfiguration.settingNamespace)
        let outcome = try Self.compileUntilAgreed(assetutilPath: configuration.assetutilPath) {
            try tool.execute(arguments: arguments,
                             environment: InterfaceBuilderDaemon.environment,
                             inputFiles: inputFiles,
                             expectedOutputFileNames: [Self.partialInfoPlistFile],
                             expectedOutputFolders: [Self.outputFolder])
        }
        let result = outcome.result

        // The symbols are a run of their own over the same catalogs, as Xcode's
        // `GenerateAssetSymbols` step is: actool told `--bundle-identifier` writes the Swift
        // and compiles nothing, and told nothing of it compiles and writes no Swift — on
        // Xcode 26.6, one run asked for both writes only the Swift. Made once the catalog
        // has compiled, since symbols for a catalog that does not are of no use.
        var symbolsResult: SimplifiedToolExecuteResult?
        if let symbols = configuration.swiftAssetSymbols, result.exitCode == 0 {
            symbolsResult = try tool.execute(arguments: common + symbols.arguments(writingTo: Self.swiftAssetSymbolsFile)
                                                      + ["--output-format", "human-readable-text"],
                                             environment: InterfaceBuilderDaemon.environment,
                                             inputFiles: inputFiles,
                                             expectedOutputFileNames: [Self.swiftAssetSymbolsFile],
                                             expectedOutputFolders: [])
        }

        let tree: NodeValue
        var partialPlist: NodeValue
        var symbols: NodeValue = .value(try [UInt8]().intern())
        if result.exitCode == 0, let plist = result.outputFiles[Self.partialInfoPlistFile] {
            partialPlist = .value(plist)
        } else {
            partialPlist = try Self.failureDocument(for: result, subject: subject).published()
        }
        if configuration.swiftAssetSymbols != nil {
            let run = symbolsResult ?? result
            if symbolsResult != nil, run.exitCode == 0, let source = run.outputFiles[Self.swiftAssetSymbolsFile] {
                symbols = .value(source)
            } else {
                symbols = try Self.failureDocument(for: run, expecting: Self.swiftAssetSymbolsFile, subject: subject).published()
            }
        }
        // A catalog that cannot be shown canonical, or that no two compiles agree on, is not
        // published at all, so neither is the plist that names its icon, nor the symbols that
        // name its colors.
        switch outcome {
        case .failed:
            tree = try result.asTreeNodeValue(folder: Self.outputFolder, tool: "actool", subject: subject)
        case .agreed(_, let entries):
            tree = .value(try TreeManifest(entries: entries).toJSON().intern())
        case .notCanonical(_, let failure):
            tree = try ErrorDocument.thrown(failure, subject: subject).published()
            partialPlist = tree
            symbols = tree
        case .varies(_, let variance):
            let catalogs = catalogManifests.map(\.manifest.baseFolderPath).sorted()
            tree = try ErrorDocument.engine(.assetCatalogVaries(catalogs: catalogs, compiles: Self.maximumCompiles, variance: variance),
                                            subject: subject).published()
            partialPlist = tree
            symbols = tree
        }

        let infoLog  = [result.infoOutput, symbolsResult?.infoOutput ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        let errorLog = [result.errorOutput, symbolsResult?.errorOutput ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
        return .init(outputValues: [Self.output:            tree,
                                    Self.partialInfoPlist:  partialPlist,
                                    Self.swiftAssetSymbols: symbols,
                                    Self.infoLog:           .value(try infoLog.intern()),
                                    Self.errorLog:          .value(try errorLog.intern())],
                     inputWireSpecs: specs)
    }

    // MARK: Compiling until the compiles agree

    /// What the compiles of one catalog came to, each with the run whose plist and logs are
    /// published: actool failed, the catalog cannot be put in canonical form, the compiles
    /// agreed on a canonical tree (`AssetCatalogAgreement`), or `maximumCompiles` did not,
    /// with the first thing that kept them from it.
    enum CompileOutcome {
        case failed(SimplifiedToolExecuteResult)
        case notCanonical(SimplifiedToolExecuteResult, Error)
        case agreed(SimplifiedToolExecuteResult, [TreeManifestEntry])
        case varies(SimplifiedToolExecuteResult, AssetCatalogVariance)

        var result: SimplifiedToolExecuteResult {
            switch self {
            case .failed(let result), .notCanonical(let result, _), .agreed(let result, _), .varies(let result, _):
                return result
            }
        }
    }

    /// actool draws a catalog's vector images into bitmaps, and the drawing is not a
    /// function of the image (`AssetCatalogAgreement` has the measurements): the pixels
    /// differ, so no canonical form can make two such files one. What can be told is which
    /// drawing is actool's own, since a different drawing was never the same twice, so the
    /// node compiles until, rendition by rendition, two compiles agree on one. A quiet
    /// machine pays one compile more than a tool that is a function of its inputs would
    /// cost. A catalog that six compiles do not agree on is refused rather than published as
    /// one of them.
    static let maximumCompiles = 6

    static func compileUntilAgreed(assetutilPath: String,
                                   compile: () throws -> SimplifiedToolExecuteResult) throws -> CompileOutcome {
        var catalogGuard: AssetCatalogGuard?
        var compiles: [AssetCatalogCompile] = []
        while true {
            let result = try compile()
            guard result.exitCode == 0 else {
                return .failed(result)
            }
            do {
                let guardInUse = try catalogGuard ?? AssetCatalogGuard(assetutil: LocalFileSystemTool(localPath: assetutilPath))
                catalogGuard = guardInUse
                compiles.append(try compiled(result, guardedBy: guardInUse))
                if let agreed = try AssetCatalogAgreement.agreed(compiles, guardedBy: guardInUse) {
                    return .agreed(agreed.compile.result, agreed.entries)
                }
            } catch let failure where failure is AssetCatalogCanonicaliserError || failure is AssetCatalogGuardError {
                return .notCanonical(result, failure)
            } catch let failure as BOMStoreError {
                return .notCanonical(result, AssetCatalogCanonicaliserError.unreadable(failure))
            }
            guard compiles.count < maximumCompiles else {
                return .varies(result, AssetCatalogAgreement.variance(of: compiles))
            }
        }
    }

    /// What actool wrote, with `Assets.car` in canonical form: nothing actool varies from
    /// compile to compile crosses the port (B-89). The canonical file must read, through
    /// `assetutil`, as the one actool wrote, or nothing is published.
    static func compiled(_ result: SimplifiedToolExecuteResult, guardedBy catalogGuard: AssetCatalogGuard) throws -> AssetCatalogCompile {
        var entries: [TreeManifestEntry] = []
        var catalog: AssetCatalogCompile.Catalog?
        for file in result.outputTrees[outputFolder] ?? [] {
            guard file.path == AssetCatalogGuard.catalogFile, case .file(let hash, let mode) = file.content else {
                entries.append(file)
                continue
            }
            let canonical     = try AssetCatalogCanonicaliser.canonicalise(try hash.resolve())
            let canonicalHash = try canonical.bytes.intern()
            let report        = try catalogGuard.check(originalHash: hash, canonicalHash: canonicalHash, canonical: canonical)
            catalog = try AssetCatalogCompile.Catalog(bytes: canonical.bytes, mode: mode, report: report)
            entries.append(TreeManifestEntry(path: file.path, hash: canonicalHash, mode: mode))
        }
        return AssetCatalogCompile(result: result, entries: entries, catalog: catalog)
    }

    /// What a failed run publishes: what actool printed, or, for a run that exits cleanly
    /// and writes no `file`, that.
    static func failureDocument(for result: SimplifiedToolExecuteResult, expecting file: String = partialInfoPlistFile,
                                subject: ErrorDocument.Subject?) -> ErrorDocument {
        result.exitCode == 0
            ? result.wroteNothingDocument(tool: "actool", paths: [file], subject: subject)
            : result.failureDocument(tool: "actool", subject: subject)
    }

    /// A compile's failure belongs to the catalog it compiles: the first by path, when a
    /// node compiles several into one `Assets.car`.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.catalogs]?.keys.min().map { .resource(path: $0) }
    }

    private static func pending(inputWireSpecs: [String: [String: GraphSpecNode]]) -> ProcessOutput {
        let pending = NodeValue.noValue(reason: .pending)
        return .init(outputValues: [output: pending, partialInfoPlist: pending, swiftAssetSymbols: pending,
                                    infoLog: pending, errorLog: pending],
                     inputWireSpecs: inputWireSpecs)
    }
}
