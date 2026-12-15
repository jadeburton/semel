// ClangPreprocessor.swift
// semel
//
// Clang preprocessor stage: runs `clang -E` on a .c file and its headers,
// producing a preprocessed .p file ready for the compiler stage.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - The language standard

/// The language standards a configuration states, one per language: `cStandard` for C and
/// Objective-C, `cxxStandard` for C++ and Objective-C++.
///
/// One key per language rather than one `std` for the package (B-48): a mixed project has
/// `.c` files that want `c17` and `.cpp` files that want `c++20`, and a single key could say
/// only one of them. Both are required, because neither language has a usable unstated
/// standard — which one clang assumes moves between releases for C (gnu99, gnu11, gnu17)
/// exactly as for C++. There is deliberately no fallback: a standard baked into Semel would
/// silently change what a previous build meant the moment Semel is upgraded.
struct ClangLanguageStandards {
    let c: String?
    let cxx: String?

    init(properties: [String: String]) {
        c   = properties["cStandard"]
        cxx = properties["cxxStandard"]
    }

    /// The `-std` value for `language`, nil for assembly, which has no standard to state.
    ///
    /// Checked here rather than in `init(properties:)` because the language is not a
    /// setting: it comes from the source file arriving on a wire. A configuration stating
    /// only `cStandard` is complete for every C file and incomplete for the first C++ one,
    /// and the error names the key that file needs, under `namespace`.
    func standard(forLanguage language: String, namespace: String) throws -> String? {
        guard !ClangPreprocessor.assemblyLanguages.contains(language) else {
            return nil
        }
        let key   = language.hasSuffix("++") ? "cxxStandard" : "cStandard"
        let value = language.hasSuffix("++") ? cxx : c

        var required = RequiredSettings(properties: value.map { [key: $0] } ?? [:],
                                        namespace: namespace)
        let standard = required.value(key)
        try required.check()
        return standard
    }
}

// MARK: - Configuration

/// The `arguments` setting a clang node's configuration may carry: extra flags a project
/// states about its build — `-DLUA_USE_MACOSX`, `-Wno-parentheses-equality` — comma-joined
/// like every list in a setting, and appended after everything the node builds itself.
/// A define belongs to the preprocessor, which is the stage that sees the macros; the
/// compiler reads preprocessed text.
func clangArguments(_ properties: [String: String]) -> [String] {
    (properties["arguments"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
}

struct ClangPreprocessorConfiguration {
    let toolDescriptor: ToolDescriptor
    /// `defines`: macros as `NAME` or `NAME=value`, comma-joined, each passed as `-D`. What
    /// a Swift package's `cSettings: [.define(…)]` becomes (B-55): a key of its own, so the
    /// converter can state a target's defines without replacing the project's `arguments`.
    let defines: [String]
    let arguments: [String]
    let environment: [String: String]
    /// Path to the SDK root (e.g. `/path/to/MacOSX.sdk`).
    /// When set, `-isysroot <sdkPath>` is passed so clang can find system headers.
    /// A machine setting, written by `semel-clang` as `clang.preprocessor.sdkPath`.
    let sdkPath: String?
    /// `sdkFingerprint`, the machine line beside `sdkPath`: carried onto the module builds
    /// this preprocess asks for, so a changed SDK makes new ones rather than waking old ones
    /// (#276).
    let sdkFingerprint: String?
    /// `cStandard` and `cxxStandard`; the one the source file's language needs is required,
    /// which `ClangLanguageStandards.standard(forLanguage:namespace:)` decides once the
    /// file itself is known.
    let standards: ClangLanguageStandards
    /// `modules`, `explicitModules`, `objectiveCARC` and `moduleName` (B-77, #276).
    let features: ClangLanguageFeatures
    let target: String  // e.g. "arm64-apple-macos14.0"
    /// `headerMapProduct`: the product a target's headers on `quoteHeaderTrees` are also
    /// imported under, `<Product>/Foo.h` (B-77 item 4). A literal from the converter.
    let headerMapProduct: String?
    /// `headersOnlyFolders`: header folders of which only the headers are placed, by path,
    /// comma-joined — a search path a package names above its target's folder, the
    /// package's root (B-77 item 4). Firebase's root holds 4,993 files, and every
    /// preprocess of every target naming it took each as a wire of its own, which is what
    /// held a server at seven gigabytes; 1,415 of them are headers. A file below one that
    /// another header folder holds as well is placed whatever it is.
    let headersOnlyFolders: [String]
    /// `optimisationLevel`, as the compiler is told it: `-O<level>`, for the macros it defines.
    let optimisationLevel: String?

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        target = required.value("target")
        try required.check()
        headerMapProduct = properties["headerMapProduct"].flatMap { $0.isEmpty ? nil : $0 }
        headersOnlyFolders = (properties["headersOnlyFolders"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        optimisationLevel = try clangOptimisationLevel(properties["optimisationLevel"], namespace: Self.settingNamespace)

        defines   = (properties["defines"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
        arguments = clangArguments(properties)
        environment = [:]
        sdkPath   = properties["sdkPath"]
        sdkFingerprint = properties[sdkFingerprintMachineSettingKey]
        standards = .init(properties: properties)
        features  = try .init(properties: properties, namespace: Self.settingNamespace, readsModuleName: true)
    }

    /// Where this node's settings live in a config file: `clang.preprocessor.<key>`.
    static let settingNamespace = derivedSettingNamespace(forTypeName: "ClangPreprocessor")
}

// MARK: - Node

public struct ClangPreprocessor: Node {
    public static let kind: UInt = 17

    /// 2: a header nobody pushed is left to clang (B-79), where version 1 failed on it.
    /// 3: a header folder is walked to the bottom, where version 2 took its top level (B-55).
    /// 4: a `.S` is preprocessed as assembly with no standard, where it was taken for C.
    /// 5: `modules`, `objectiveCARC` and `moduleName` reach the command line (B-77).
    /// 6: a header folder's tree is asked for, where its subfolders were walked (B-135).
    /// 7: the target's own module is handed on as text, without the `#pragma clang module
    /// begin`/`end` that mark it (B-77).
    /// 8: several wires on a one-wire port are an error naming them, where one was taken
    /// (B-141).
    /// 9: a failure is published as an `ErrorDocument`, the typed value a client renders,
    /// where it was a sentence (B-145).
    /// 10: the fingerprint of the SDK tree at `sdkPath` is in the key (B-47).
    /// 11: under ARC, the `arc_cf_code_audited` regions of the headers an Objective-C source
    /// reads as text are written back around their text (`ClangAuditedRegions`, B-77 item 4).
    /// 12: an import of the target's own module is taken out of its text with the module's
    /// begin and end, and a headers-only folder places only its headers (B-77 item 4).
    /// 13: with `explicitModules`, an Objective-C source is scanned, the modules it imports
    /// are built by nodes of their own and handed to `clang -E` as `.pcm` files, and the
    /// closure of them is published on `precompiledModules`, which holds the empty file
    /// otherwise (#276).
    /// 14: a configuration that does not state `explicitModules` builds the modules
    /// explicitly; `explicitModules=false` turns it off (#276, milestone 4).
    public static let implementationVersion = 14

    /// `preprocessed` with the `#pragma clang module begin`/`end` lines around the target's
    /// own module taken out, and everything between them kept.
    ///
    /// With modules and `-fmodule-name`, a header of the module being built is included as
    /// text, as it should be, but when a module map in a header folder covers it — a
    /// target's own `include/module.modulemap`, CodeEditTextViewObjC's — `-E` marks the text
    /// as that module's with the two pragmas, so that a compile of it rebuilds the module.
    /// The compiler, handed the text alone, fails on the first: `must specify
    /// '-fmodule-name'`, and with it `no module map available`, since the map is not among
    /// its inputs. Without them the text is what it is in SwiftPM's build of the file, the
    /// target's headers read as text. Any other module's pragmas are kept, begin and end
    /// paired, though `-E` writes an import for another module's header, never a begin.
    ///
    /// An import of the target's own module is taken out as well. `-E` writes one where a
    /// header of the module is imported again after its text came in: FBLPromises'
    /// `FBLPromise+Async.h` imports `"FBLPromise.h"`, already included, and the text holds
    /// `#pragma clang module import FBLPromises /* clang -E: implicit import … */`. The
    /// compiler, which has no map for the module it is compiling, fails on it with `module
    /// 'FBLPromises' not found`, and what it would load is in the text already (B-77
    /// item 4).
    /// Bytes, not a string: preprocessed text holds whatever bytes its string literals do.
    static func ownModuleAsText(_ preprocessed: [UInt8], moduleName: String) -> [UInt8] {
        let beginPrefix  = Array("#pragma clang module begin ".utf8)
        let endPrefix    = Array("#pragma clang module end".utf8)
        let importPrefix = Array("#pragma clang module import ".utf8)
        let ownModule    = Array(moduleName.utf8)
        /// Whether the module a pragma line names after `prefix` is the own module or one of
        /// its submodules.
        func namesOwnModule(_ line: ArraySlice<UInt8>, after prefix: [UInt8]) -> Bool {
            let named = line.dropFirst(prefix.count).prefix { $0 != UInt8(ascii: " ") && $0 != UInt8(ascii: "\t") }
            return named.elementsEqual(ownModule)
                || (named.starts(with: ownModule) && named.dropFirst(ownModule.count).first == UInt8(ascii: "."))
        }
        let lines = preprocessed.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        var keptLines: [ArraySlice<UInt8>] = []
        keptLines.reserveCapacity(lines.count)
        // For each begin still open, whether it was taken out, so its end goes with it.
        var openBegins: [Bool] = []
        for line in lines {
            switch true {
            case line.starts(with: beginPrefix):
                let isOwn = namesOwnModule(line, after: beginPrefix)
                openBegins.append(isOwn)
                if isOwn {
                    continue
                }
            case line.starts(with: endPrefix):
                if openBegins.popLast() == true {
                    continue
                }
            case line.starts(with: importPrefix):
                if namesOwnModule(line, after: importPrefix) {
                    continue
                }
            default:
                break
            }
            keptLines.append(line)
        }
        return Array(keptLines.joined(separator: [UInt8(ascii: "\n")]))
    }

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    // MARK: Ports

    static let configuration = "configuration"
    static let sourceFileInput = "input"
    static let includeFileLists = "includeFileLists"
    static let headerInputFiles = "headerInputFiles"
    /// Folder manifests, keyed by folder path. Given, every file under each folder, at any
    /// depth, is placed in the sandbox and the folder becomes an `-I`, and the include
    /// finder is not used: a C target inside a Swift package (swift-cmark) includes headers
    /// by search path — `#include <parser.h>` from another folder — which the finder,
    /// resolving quoted includes beside the including file only, cannot see. Hand-written
    /// formulas keep the finder; the converter generates this form (B-54).
    static let headerFolders = "headerFolders"
    /// The subtree manifest of each header folder, keyed by the folder's path: what brings
    /// a nested header — `include/openssl/ssl.h`, a source's sibling in `src/lib/` — on the
    /// pass after the first however deep it is (B-55, B-135). Only the folders on
    /// `headerFolders` are `-I`s; a file below one is placed at its input-file-system path,
    /// which is its path relative to that folder's `-I` and to the file that includes it.
    static let headerFolderTrees = "headerFolderTrees"
    /// `GCC_PREFIX_HEADER` (B-77): one wire, keyed by the header's input-file-system path,
    /// placed there and forced in ahead of the source with `-include`, as Xcode forces it
    /// into every C-family source of a target that names one.
    static let prefixHeader = "prefixHeader"
    /// Trees of a target's headers, each placed under its wire's key — the folder the
    /// tree's paths are relative to — with every folder of the tree that holds a file an
    /// `-iquote`, in path order. This is Xcode's header map laid out as the folders it would
    /// have found: `#import "Foo.h"` finds a header of the project by name wherever it sits
    /// (B-77). Never a `.hmap`, whose entries are absolute paths, and never `-I`: an angle
    /// include does not search a header map's bare names.
    static let quoteHeaderTrees = "quoteHeaderTrees"
    /// Trees of headers each placed under its wire's key, which is an `-I`, in key order: a
    /// target's own headers laid under `<Product>/`, the header map's `#import
    /// <Product/Foo.h>`, and the Objective-C interface a target's Swift writes (B-77).
    static let headerTrees = "headerTrees"
    /// Trees of frameworks, merged under `frameworks`, which is the `-F`: a vendored
    /// framework the project links, and one a target of the project builds (B-77).
    static let frameworkTrees = "frameworkTrees"
    /// The sandbox folder the framework trees are merged into.
    static let frameworksFolder = "frameworks"
    /// The module trees of the package products the target links (`ClangModuleTrees`).
    static let moduleTrees = "moduleTrees"
    /// With `explicitModules`, the scan of the source (`ClangModuleScanner`), one wire,
    /// asked for once every header is in (#276).
    static let moduleScan = "moduleScan"
    /// The one wire on `moduleScan`.
    static let moduleScanWire = "scan"
    /// As an input, with `explicitModules`: the closure of each module the source imports,
    /// by the module's name, from the `ClangModuleBuilder` its scan describes. As an output,
    /// the closures merged, which the compiler loads the same modules from; the empty file
    /// when the source's modules are implicit, or it has none (#276).
    static let precompiledModules = "precompiledModules"
    static let output = "output"
    static let errorLog = "errorLog"
    static let infoLog = "infoLog"

    /// The static ports whose wires a module scan reads as this node does, each by the
    /// source of the same wire here (`ProcessInput.source(ofWire:onPort:)`).
    static let portsAScanReads = [configuration, sourceFileInput, headerFolders, prefixHeader, quoteHeaderTrees,
                                  headerTrees, frameworkTrees, moduleTrees]

    /// A header nobody pushed is tolerated on `headerInputFiles` (see `absentHeaderPaths`),
    /// so a report does not name it: whether it is needed is clang's to say, and it says so
    /// in this node's own error when it is.
    public static let descriptor = NodeDescriptor(
        inputPorts: [
            .required(configuration),
            .required(sourceFileInput),
            .dynamic(includeFileLists),
            .dynamic(headerInputFiles),
            // Optional rather than dynamic: a formula can wire only a static port, and
            // this one is wired by the generated formula, not by this node's own specs.
            .optional(headerFolders, .many),
            .optional(prefixHeader),
            .optional(quoteHeaderTrees, .many),
            .optional(headerTrees, .many),
            .optional(frameworkTrees, .many),
            .optional(moduleTrees, .many),
            .dynamic(headerFolderTrees),
            .dynamic(moduleScan),
            .dynamic(precompiledModules),
        ],
        outputPorts: [output, precompiledModules, errorLog, infoLog],
        inputPortsToleratingAbsentValue: [headerInputFiles]
    )

    // MARK: Processing

    struct ClangPreprocessorInputs {
        let configuration: ClangPreprocessorConfiguration
        let inputSourceFile: FileNameAndContent
        let headerFiles: [FileNameAndContent]
        /// Headers the include finder named that nobody has pushed: the file does not exist.
        /// The finder reads quoted includes without evaluating a conditional, so SQLite's
        /// amalgamation names `windows.h`, `mingw.h` and a configure step's `sqlite_cfg.h`
        /// under `#if`s that are false on this machine (B-79). Such a header is left out of
        /// the sandbox and clang decides: an `#include` it reaches fails as "file not found",
        /// the node's own error, and one it skips costs nothing.
        let absentHeaderPaths: [String]
        let includePathLists: [String: [String]]

        /// Every header on a wire, present or absent: what the run waits on is each named
        /// header having arrived, and an absent one has arrived as far as it ever will.
        var wiredHeaderCount: Int { headerFiles.count + absentHeaderPaths.count }

        /// The same, by path.
        var wiredHeaderPaths: Set<String> { Set(headerFiles.map(\.filePath) + absentHeaderPaths) }

        /// The folders on `headerFolders`, ordered by wire key so the command line is
        /// the same for the same inputs.
        let headerFolderManifests: [(String, FolderManifest)]

        /// The trees of those folders that have arrived, keyed by the folder's path.
        let headerFolderTrees: [String: FolderSubtreeManifest]

        /// What the prefix header and the header and framework trees place in the sandbox.
        let placed: PlacedHeaders

        /// The input as it came: a module scan reads this node's static wires by their
        /// sources, which only the input can name (`ProcessInput.source(ofWire:onPort:)`).
        let processInput: ProcessInput

        /// What has arrived on `moduleScan`, nil when nothing is wired there yet.
        var moduleScanValue: NodeValue? {
            processInput.inputValues[ClangPreprocessor.moduleScan]?[ClangPreprocessor.moduleScanWire]
        }

        /// What has arrived on `precompiledModules`, by module name.
        var precompiledModuleValues: [String: NodeValue] {
            processInput.inputValues[ClangPreprocessor.precompiledModules] ?? [:]
        }

        init(input: ProcessInput) throws {
            processInput = input
            headerFolderManifests = FolderTreeWalk.manifests(in: input, port: ClangPreprocessor.headerFolders)
                .map { ($0.key, $0.manifest) }
            headerFolderTrees = FolderTreeWalk.trees(in: input, port: ClangPreprocessor.headerFolderTrees)

            let configurationString = try input.onlyWire(onRequiredPort: ClangCompiler.configuration).value.expectValue().resolveAsString()
            configuration = try .init(properties: [String: String](plainText: configurationString))
            placed = try PlacedHeaders(input: input, headerMapProduct: configuration.headerMapProduct)

            let sourceFileInput = try input.onlyWire(onRequiredPort: ClangPreprocessor.sourceFileInput)
            inputSourceFile = .init(filePath: sourceFileInput.key, hash: try sourceFileInput.value.expectValue())

            let headerInputFiles = try input.wires(on: ClangPreprocessor.headerInputFiles)

            var headerFiles: [FileNameAndContent] = []
            var absentHeaderPaths: [String] = []

            for (headerFileName, nodeValue) in headerInputFiles {
                if case .noValue(reason: .initializing) = nodeValue {
                    absentHeaderPaths.append(headerFileName)
                    continue
                }
                headerFiles.append(.init(filePath: headerFileName, hash: try nodeValue.expectValue()))
            }

            self.headerFiles = headerFiles
            self.absentHeaderPaths = absentHeaderPaths

            includePathLists = try Dictionary(uniqueKeysWithValues: input.wires(on: ClangPreprocessor.includeFileLists).map { includeFilesValue in
                let wireName = includeFilesValue.key
                let list = try includeFilesValue.value
                    .expectValue()
                    .resolveAsString()
                    .split(separator: "\n")
                    .map { String($0) }
                return (wireName, list)
            })
        }
    }

    /// The headers a target places for its sources beside what its header folders hold, and
    /// the search paths they make (B-77). Each list is in a stated order — wires by key,
    /// folders by path — so the same inputs make the same command line.
    struct PlacedHeaders {
        /// Every file the trees and the prefix header place, each once, by path.
        var files: [FileNameAndContent] = []
        /// Each folder holding a file of a tree on `quoteHeaderTrees`, sorted: the `-iquote`s.
        var quoteFolders: [String] = []
        /// The header map's folder when there is one, then the keys of `headerTrees`,
        /// sorted: the `-I`s.
        var includeFolders: [String] = []
        /// Whether a framework tree placed anything under `frameworks`: the `-F`.
        var hasFrameworks = false
        /// Each folder of the module trees holding a module map, sorted: `-I`s after the trees'.
        var moduleSearchPaths: [String] = []
        /// The prefix header's path, `-include`'s argument.
        var prefixHeader: String?

        init() {}

        /// The sandbox folder the header map's `<Product>/Foo.h` names are laid under.
        static let headerMapFolder = "header-map"

        /// `headerMapProduct` names the product a target's headers are imported under as
        /// well as by name: each header of the quote trees is reachable as `<Product>/Foo.h`
        /// too, the first of each name in path order, through a link under `header-map`, an
        /// `-I`. A link and not a copy: clang knows a header by the file it is, so
        /// `#import <QueryKit/QKQueryTypes.h>` and `#import "QKQueryTypes.h"` are one import
        /// of one file, where two copies would define everything in it twice — as Xcode's
        /// header map points both names at the one header.
        init(input: ProcessInput, headerMapProduct: String? = nil) throws {
            var byPath: [String: FileNameAndContent] = [:]
            func place(_ file: FileNameAndContent) {
                if byPath[file.filePath] == nil {
                    byPath[file.filePath] = file
                }
            }
            if input.inputValues[ClangPreprocessor.prefixHeader] != nil,
               let wire = try input.onlyWire(onOptionalPort: ClangPreprocessor.prefixHeader) {
                place(FileNameAndContent(filePath: wire.key, hash: try wire.value.expectValue()))
                prefixHeader = wire.key
            }
            var foldersHoldingAHeader = Set<String>()
            for (key, value) in (input.inputValues[ClangPreprocessor.quoteHeaderTrees] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let tree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
                for entry in tree.entries {
                    let file = entry.placed(under: Path(key)).asInputFile
                    place(file)
                    if file.symbolicLinkTarget == nil, let folder = Path(file.filePath).deletingLastComponent {
                        foldersHoldingAHeader.insert(folder.string)
                    }
                }
            }
            quoteFolders = foldersHoldingAHeader.sorted()
            if let headerMapProduct, !foldersHoldingAHeader.isEmpty {
                let headers = byPath.keys.sorted().filter { path in
                    byPath[path]?.symbolicLinkTarget == nil && foldersHoldingAHeader.contains(Path(path).deletingLastComponent?.string ?? "")
                }
                var names = Set<String>()
                for header in headers {
                    guard let name = Path(header).lastComponent, names.insert(name).inserted else {
                        continue
                    }
                    // From `header-map/<Product>/` back to the sandbox's root, then down.
                    place(FileNameAndContent(symbolicLinkAt: "\(Self.headerMapFolder)/\(headerMapProduct)/\(name)",
                                             target: "../../\(header)"))
                }
                includeFolders.append(Self.headerMapFolder)
            }
            for (key, value) in (input.inputValues[ClangPreprocessor.headerTrees] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let tree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try value.expectValue().resolveAsString())
                tree.entries.forEach { place($0.placed(under: Path(key)).asInputFile) }
                includeFolders.append(key)
            }
            let frameworkFiles = try TreeManifest.mergedInputFiles(in: input, port: ClangPreprocessor.frameworkTrees,
                                                                   under: ClangPreprocessor.frameworksFolder)
            frameworkFiles.forEach(place)
            hasFrameworks = !frameworkFiles.isEmpty
            let modules = try ClangModuleTrees(input: input, port: ClangPreprocessor.moduleTrees)
            modules.files.forEach(place)
            moduleSearchPaths = modules.searchPaths
            files = byPath.keys.sorted().compactMap { byPath[$0] }
        }

        /// The flags, in the order Xcode passes their kinds: the quoted folders, then the
        /// trees' `-I`s, then the frameworks.
        var searchArguments: [String] {
            quoteFolders.flatMap { ["-iquote", $0] }
                + includeFolders.flatMap { ["-I", $0] }
                + moduleSearchPaths.flatMap { ["-I", $0] }
                + (hasFrameworks ? ["-F", ClangPreprocessor.frameworksFolder] : [])
        }
    }

    struct ClangPreprocessorOutputs {
        let output: NodeValue
        let errorLog: NodeValue
        let infoLog: NodeValue
        /// The merged closures of the modules the source imports, or the empty file when
        /// its modules are implicit; on a run that stops short, what stopped it.
        let precompiledModules: NodeValue

        let headerInputFilesWireSpecs: [String: GraphSpecNode]
        let includeFileListWireSpecs: [String: GraphSpecNode]
        let headerFolderTreeWireSpecs: [String: GraphSpecNode]
        let moduleScanWireSpecs: [String: GraphSpecNode]
        let precompiledModuleWireSpecs: [String: GraphSpecNode]

        /// Every output port carrying `state`: a run that waits or fails says so on each.
        init(state: NodeValue, demands: Demands) {
            self.init(output: state, errorLog: state, infoLog: state, precompiledModules: state, demands: demands)
        }

        init(output: NodeValue, errorLog: NodeValue, infoLog: NodeValue, precompiledModules: NodeValue, demands: Demands) {
            self.output                     = output
            self.errorLog                   = errorLog
            self.infoLog                    = infoLog
            self.precompiledModules         = precompiledModules
            headerInputFilesWireSpecs       = demands.headerInputFiles
            includeFileListWireSpecs        = demands.includeFileLists
            headerFolderTreeWireSpecs       = demands.headerFolderTrees
            moduleScanWireSpecs             = demands.moduleScan
            precompiledModuleWireSpecs      = demands.precompiledModules
        }

        func asProcessOutput() -> ProcessOutput {
            return .init(outputValues: [ClangPreprocessor.output: output,
                                        ClangPreprocessor.precompiledModules: precompiledModules,
                                        ClangPreprocessor.errorLog: errorLog,
                                        ClangPreprocessor.infoLog: infoLog],
                         inputWireSpecs: [ClangPreprocessor.headerInputFiles: headerInputFilesWireSpecs,
                                          ClangPreprocessor.includeFileLists: includeFileListWireSpecs,
                                          ClangPreprocessor.headerFolderTrees: headerFolderTreeWireSpecs,
                                          ClangPreprocessor.moduleScan: moduleScanWireSpecs,
                                          ClangPreprocessor.precompiledModules: precompiledModuleWireSpecs])
        }
    }

    /// What a run asks for on each dynamic port: every run names all five, so a demand a
    /// run no longer makes — a scan, once the setting is off — is let go.
    struct Demands {
        var headerInputFiles: [String: GraphSpecNode] = [:]
        var includeFileLists: [String: GraphSpecNode] = [:]
        var headerFolderTrees: [String: GraphSpecNode] = [:]
        var moduleScan: [String: GraphSpecNode] = [:]
        var precompiledModules: [String: GraphSpecNode] = [:]
    }

    /// A preprocess's failure belongs to the source it reads, by the wire's key.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.sourceFileInput]?.keys.min().map { .source(path: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        try process(inputs: try .init(input: input)).asProcessOutput()
    }

    /// clang's `-x` for a `.S` file: assembly with `#include`s and macros. A preprocessed
    /// `.S.p` is compiled under the same name, as a preprocessed `.c.p` is compiled as C —
    /// running the preprocessor again over its output changes nothing.
    static let assemblyWithPreprocessor = "assembler-with-cpp"
    /// clang's `-x` for a `.s` file, which has no preprocessing phase: the compiler takes
    /// it as it is, and a formula does not preprocess it.
    static let assembly = "assembler"
    static let assemblyLanguages: Set<String> = [assemblyWithPreprocessor, assembly]

    /// What a headers-only folder places: the extensions of a header, lowercased.
    static let headerExtensions: Set<String> = ["h", "hh", "hpp", "hxx", "h++", "inc", "def", "ipp", "tcc", "modulemap"]

    /// The source a preprocessed file was made from: its name without the `.p` this stage
    /// writes, which is what a compile's failure belongs to.
    static func sourcePath(ofPreprocessed filePath: String) -> String {
        filePath.hasSuffix(".p") ? String(filePath.dropLast(2)) : filePath
    }

    /// Returns the clang `-x` language for `filePath`, handling raw source files (`.cpp`),
    /// preprocessed files (`.cpp.p`) and object files (`.cpp.p.o`): the source suffix is
    /// what is left once the stage suffixes are stripped.
    ///
    /// Case matters for three suffixes: `.C` is C++ by convention on case-sensitive systems,
    /// and `.c` is C; `.S` is assembly the preprocessor runs over, and `.s` assembly as it
    /// is (B-55). Every other suffix is matched case-insensitively (`.CPP` is still C++).
    static func language(for filePath: String) -> String {
        var name = filePath
        if name.hasSuffix(".o") { name.removeLast(2) }
        if name.hasSuffix(".p") { name.removeLast(2) }

        if name.hasSuffix(".C") {
            return "c++"
        }
        if name.hasSuffix(".S") {
            return assemblyWithPreprocessor
        }
        if name.hasSuffix(".s") {
            return assembly
        }
        let lower = name.lowercased()
        if lower.hasSuffix(".mm") {
            return "objective-c++"
        }
        if lower.hasSuffix(".m") {
            return "objective-c"
        }
        let cxxSuffixes = [".cpp", ".cc", ".cxx", ".c++"]
        return cxxSuffixes.contains(where: { lower.hasSuffix($0) }) ? "c++" : "c"
    }

    /// A preprocess's command and what its sandbox holds, built once for the preprocessor and
    /// for the scan of its source, which has to read what the preprocessor reads.
    struct Command {
        let language: String
        let outputFilename: String
        let arguments: [String]
        /// The arguments built from settings, so a clang diagnostic about one of them can
        /// name the key behind it (B-98).
        let settings: [SettingArgument]
        let inputFiles: [FileNameAndContent]
    }

    /// The command that preprocesses `sourceFile` with the headers given, its modules found
    /// as `loading` says.
    static func command(configuration: ClangPreprocessorConfiguration,
                        sourceFile: FileNameAndContent,
                        headerFiles: [FileNameAndContent],
                        headerFolderPaths: [String],
                        placed: PlacedHeaders,
                        loading: ClangLanguageFeatures.ModuleLoading) throws -> Command {
        let outputFilename = sourceFile.filePath + ".p"

        var arguments = [String]()
        var settings = [SettingArgument]()
        let namespace = ClangPreprocessorConfiguration.settingNamespace

        // Preprocess only.
        let language = Self.language(for: sourceFile.filePath)
        arguments.append("-E")
        arguments.append("-x"); arguments.append(language)
        // The level the source is compiled at defines `__OPTIMIZE__` and `__OPTIMIZE_SIZE__`,
        // which code branches on, so the preprocessing is told it too.
        if let level = configuration.optimisationLevel {
            arguments.append("-O\(level)")
        }
        arguments.append(contentsOf: placed.searchArguments)
        arguments.append("-I"); arguments.append(".")
        // Each header folder is a search path: files are placed in the sandbox at their
        // input-file-system path, so the folder's path is its sandbox-relative directory.
        for folderPath in headerFolderPaths {
            arguments.append("-I"); arguments.append(folderPath)
        }
        if let prefixHeader = placed.prefixHeader {
            arguments.append("-include"); arguments.append(prefixHeader)
        }

        if let standard = try configuration.standards.standard(
            forLanguage: language,
            namespace: ClangPreprocessorConfiguration.settingNamespace) {
            arguments.append("-std=\(standard)")
        }

        if let sdkPath = configuration.sdkPath {
            // -isysroot locates the SDK without stripping the compiler's own include
            // paths (-nostdinc would do that, breaking C++ standard-library headers
            // which live in the toolchain, not the SDK).
            arguments.append("-isysroot"); arguments.append(sdkPath)
            settings.append(.clangSysroot(key: "\(namespace).sdkPath", value: sdkPath))
        }

        arguments.append("-target"); arguments.append(configuration.target)
        settings.append(.clangTarget(key: "\(namespace).target", value: configuration.target))
        arguments.append(contentsOf: configuration.features.arguments(forLanguage: language, loading: loading))
        arguments.append(sourceFile.filePath)
        arguments.append("-o"); arguments.append(outputFilename)
        // Before `arguments`, so a project's own flags can still undefine or redefine one.
        arguments.append(contentsOf: configuration.defines.map { "-D\($0)" })
        arguments.append(contentsOf: configuration.arguments)

        var inputFiles: [FileNameAndContent] = [.init(filePath: sourceFile.filePath, hash: sourceFile.hash)]

        inputFiles.append(contentsOf: headerFiles)
        // A header a tree places at a path a header folder already fills is that file.
        let placedPaths = Set(inputFiles.map(\.filePath))
        inputFiles.append(contentsOf: placed.files.filter { !placedPaths.contains($0.filePath) })

        return Command(language: language, outputFilename: outputFilename, arguments: arguments, settings: settings,
                       inputFiles: inputFiles)
    }

    /// The run once every header is in. With `explicitModules` and a source that loads
    /// modules, it takes up to three passes (#276): the scan of the source is asked for;
    /// with the scan in, a build of each module the source imports, whose own dependencies'
    /// builds are inside its spec; with every build in, `clang -E` loads the `.pcm` files
    /// they made, and the closure of them is published for the compiler. Each pass before
    /// the last publishes what it waits for, as the header walk does.
    private func runPreprocessor(inputs: ClangPreprocessorInputs, demands: Demands) throws -> ClangPreprocessorOutputs {
        let language = Self.language(for: inputs.inputSourceFile.filePath)
        guard inputs.configuration.features.buildsModulesExplicitly(forLanguage: language) else {
            return try preprocess(inputs: inputs, loading: .implicit, precompiled: nil, demands: demands)
        }
        var demands = demands
        let source = inputs.inputSourceFile.filePath
        demands.moduleScan = [Self.moduleScanWire: ClangModuleScanner.spec(demandedBy: inputs.processInput,
                                                                           headerFiles: demands.headerInputFiles)]
        guard let scanHash = try Self.arrived(inputs.moduleScanValue) else {
            let waiting = try ErrorDocument.engine(.inputsWithoutValue(kind: .moduleScan, paths: [source]),
                                                   subject: .source(path: source)).published()
            return .init(state: waiting, demands: demands)
        }
        let scan: ClangModuleScan = try TypeRegistry.decodeAndCast(encodedJSON: try scanHash.resolveAsString())

        var builders = try ClangModuleBuilderSpecs(scan: scan, inputs: inputs)
        var closureSpecs: [String: GraphSpecNode] = [:]
        for name in scan.imports {
            closureSpecs[name] = try builders.spec(of: name).port(ClangModuleBuilder.closure)
        }
        demands.precompiledModules = closureSpecs

        var merge = TreeMerge()
        var awaited: [String] = []
        for name in scan.imports {
            guard let closureHash = try Self.arrived(inputs.precompiledModuleValues[name]) else {
                awaited.append(name)
                continue
            }
            let closure: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try closureHash.resolveAsString())
            if let collision = merge.add(closure.entries, from: name) {
                throw collision
            }
        }
        guard awaited.isEmpty else {
            let waiting = try ErrorDocument.engine(.inputsWithoutValue(kind: .precompiledModules, paths: awaited),
                                                   subject: .source(path: source)).published()
            return .init(state: waiting, demands: demands)
        }
        let moduleFiles = Dictionary(uniqueKeysWithValues: scan.imports.map { ($0, ClangModuleScan.modulePath(of: $0)) })
        // Every module's map, so that a module the text loads resolves what its map says
        // relative to the map's folder: a `.pcm` is built with `-fmodule-file-home-is-cwd`,
        // and without its map a relative `umbrella "."` — the SDK's `libDER` has one — names
        // this sandbox, and claims each header the source reads as text.
        let moduleMaps = Set(scan.modules.map(\.moduleMap).filter { !$0.isEmpty }).sorted()
        return try preprocess(inputs: inputs, loading: .explicit(moduleFiles: moduleFiles, moduleMaps: moduleMaps),
                              precompiled: merge.manifest, demands: demands)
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

    /// `clang -E`, with the `.pcm` files of `precompiled` placed when the modules are
    /// explicit, and the text made what the compiler is to read.
    private func preprocess(inputs: ClangPreprocessorInputs, loading: ClangLanguageFeatures.ModuleLoading,
                            precompiled: TreeManifest?, demands: Demands) throws -> ClangPreprocessorOutputs {
        let command = try Self.command(configuration: inputs.configuration,
                                       sourceFile: inputs.inputSourceFile,
                                       headerFiles: inputs.headerFiles,
                                       headerFolderPaths: inputs.headerFolderManifests.map(\.1.baseFolderPath),
                                       placed: inputs.placed,
                                       loading: loading)
        let language = command.language
        let inputFiles = command.inputFiles + (precompiled?.entries.map(\.asInputFile) ?? [])

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: inputs.configuration.toolDescriptor,
                                                        namespace:  ClangPreprocessorConfiguration.settingNamespace)

        let result = try tool.execute(arguments: command.arguments,
                                      environment: inputs.configuration.environment,
                                      inputFiles: inputFiles,
                                      expectedOutputFileNames: [command.outputFilename])

        var output = try result.asOutputNodeValue(tool: "clang", subject: .source(path: inputs.inputSourceFile.filePath),
                                                  settings: command.settings)
        if let moduleName = inputs.configuration.features.moduleName,
           inputs.configuration.features.loadsModules(forLanguage: language),
           case .value(let preprocessed) = output {
            output = .value(try Self.ownModuleAsText(try preprocessed.resolve(), moduleName: moduleName).intern())
        }
        if inputs.configuration.features.objectiveCARC, language.hasPrefix("objective-c"), case .value(let preprocessed) = output {
            let text = try preprocessed.resolve()
            let kept = ClangAuditedRegions.keepingRegions(in: text,
                                                          facts: Self.auditFacts(inputFiles: inputFiles,
                                                                                 sdkPath: inputs.configuration.sdkPath))
            if kept != text {
                output = .value(try kept.intern())
            }
        }

        // The compiler is told by this port's value whether the text's modules are explicit:
        // the closure when they are, the empty file when not.
        let precompiledModules: NodeValue
        switch (output, precompiled) {
        case (.value, let precompiled?):
            precompiledModules = .value(try precompiled.toJSON().intern())
        case (.value, nil):
            precompiledModules = .value(try [UInt8]().intern())
        case (.noValue, _):
            precompiledModules = output
        }
        return .init(output: output,
                     errorLog: .value(try result.errorOutput.intern()),
                     infoLog: .value(try result.infoOutput.intern()),
                     precompiledModules: precompiledModules,
                     demands: demands)
    }

    /// What a header the preprocessed text names says about its audited regions: an input
    /// by its content, a header of the SDK read where it is — the SDK's fingerprint is in
    /// the key, which is what covers reading it (B-47) — and anything else, a header of the
    /// toolchain's own, as having none.
    static func auditFacts(inputFiles: [FileNameAndContent], sdkPath: String?) -> (String) -> ClangAuditedRegions.FileFacts {
        let inputs = Dictionary(inputFiles.map { ($0.filePath, $0) }, uniquingKeysWith: { first, _ in first })
        return { path in
            if let input = inputs[path] {
                guard input.symbolicLinkTarget == nil else {
                    return .none
                }
                return ClangAuditedRegions.cachedFacts(key: "hash \(input.hash)") { try? DataObjectStore.shared.read(hash: input.hash) }
            }
            guard let sdkPath, !sdkPath.isEmpty, path.hasPrefix(sdkPath.hasSuffix("/") ? sdkPath : sdkPath + "/") else {
                return .none
            }
            return ClangAuditedRegions.cachedFacts(key: "path \(path)") { FileManager.default.contents(atPath: path).map { Array($0) } }
        }
    }

    func process(inputs: ClangPreprocessorInputs) throws -> ClangPreprocessorOutputs {

        // Folders given: every file under them is a header input, no finder is consulted,
        // and the run waits until the walk is done and all of them are on the wire.
        if !inputs.headerFolderManifests.isEmpty {
            // Each folder's tree, asked for on the first pass with the folder's own files and
            // read down once it is in (B-135); a hidden folder is not entered, as a formula's
            // `**` does not enter one. A folder that is itself on `headerFolders` — a
            // target's `include`, below the target's own folder — is reached from both, and
            // its files are one set of wires.
            var treeSpecs = [String: GraphSpecNode]()
            var reached: [String: FolderManifest] = [:]
            for manifest in inputs.headerFolderManifests.map(\.1) {
                let rootPath = manifest.baseFolderPath
                treeSpecs[rootPath] = .folderTree(at: rootPath)
                guard let tree = inputs.headerFolderTrees[rootPath] else {
                    reached[rootPath] = manifest
                    continue
                }
                let below = try tree.folderManifests(at: rootPath) { subfolder in
                    Path(subfolder).lastComponent?.hasPrefix(".") == false
                }
                reached.merge(below) { existing, _ in existing }
            }
            // The source itself sits in its own folder and is already an input. Below a
            // headers-only folder, a file no other header folder holds is placed when it is a
            // header.
            let restricted = inputs.configuration.headersOnlyFolders
            let unrestricted = inputs.headerFolderManifests.map(\.1.baseFolderPath).filter { !restricted.contains($0) }
            func isUnder(_ path: String, _ folder: String) -> Bool { path.hasPrefix(folder + "/") }
            let folderFileSpecs = FolderTreeWalk.fileSpecs(of: reached.keys.sorted().compactMap { reached[$0] }) { path in
                guard path != inputs.inputSourceFile.filePath else {
                    return false
                }
                guard restricted.contains(where: { isUnder(path, $0) }), !unrestricted.contains(where: { isUnder(path, $0) }) else {
                    return true
                }
                return Self.headerExtensions.contains((path as NSString).pathExtension.lowercased())
            }

            let demands = Demands(headerInputFiles: folderFileSpecs, headerFolderTrees: treeSpecs)
            let treesArrived = treeSpecs.keys.allSatisfy { inputs.headerFolderTrees[$0] != nil }
            guard treesArrived, inputs.wiredHeaderPaths == Set(folderFileSpecs.keys) else {
                let awaited = treeSpecs.keys.sorted().filter { inputs.headerFolderTrees[$0] == nil }
                    + Set(folderFileSpecs.keys).subtracting(inputs.wiredHeaderPaths)
                let error = try ErrorDocument.engine(.inputsWithoutValue(kind: .headerFolders, paths: Array(Set(awaited)).sorted()),
                                                     subject: .source(path: inputs.inputSourceFile.filePath)).published()
                return .init(state: error, demands: demands)
            }
            return try runPreprocessor(inputs: inputs, demands: demands)
        }

        var headerInputFilesWireSpecs = [String: GraphSpecNode]()

        let setOfIncludeFiles: Set<String> = Set(inputs.includePathLists.flatMap { (_, list) in list })

        let aggregatedIncludePathList: [String] = .init(setOfIncludeFiles)

        for includePath in aggregatedIncludePathList {
            headerInputFilesWireSpecs[includePath] = .staticFile(at: includePath)
        }

        var includeFileListWireSpecs = [String: GraphSpecNode]()

        for sourcePath in (aggregatedIncludePathList + [inputs.inputSourceFile.filePath]) {
            includeFileListWireSpecs[sourcePath] = GraphSpecNode(
                ClangIncludeFinder.self,
                inputs: [ClangIncludeFinder.sourceFileInputPort: [sourcePath: .staticFile(at: sourcePath)]]
            ).port(ClangIncludeFinder.includePathListOutputPort)
        }

        // There must be one ClangIncludeFinder attached to the .c file.

        let demands = Demands(headerInputFiles: headerInputFilesWireSpecs, includeFileLists: includeFileListWireSpecs)
        if inputs.includePathLists[inputs.inputSourceFile.filePath] == nil {
            let error = try ErrorDocument.engine(.inputsWithoutValue(kind: .includeFiles, paths: [inputs.inputSourceFile.filePath]),
                                                 subject: .source(path: inputs.inputSourceFile.filePath)).published()
            return .init(state: error, demands: demands)
        }

        // do we have input wires for each of the Headers mentioned in the aggregated Include list?
        //    no -> set our output to Error but set our Expected Header File Wires to equal the Include List, so that new wires will be connected
        //          that will cause us to be scheduled for processing a second time. and connecting a new wire instantly causes all downstream
        //          nodes' outputs to go to Pending, including us.
        //    yes -> proceed to running the preprocessor
        guard inputs.wiredHeaderCount == aggregatedIncludePathList.count else {
            let error = try ErrorDocument.engine(.inputsWithoutValue(kind: .includeFiles, paths: aggregatedIncludePathList.sorted()),
                                                 subject: .source(path: inputs.inputSourceFile.filePath)).published()
            return .init(state: error, demands: demands)
        }

        return try runPreprocessor(inputs: inputs, demands: demands)
    }
}
