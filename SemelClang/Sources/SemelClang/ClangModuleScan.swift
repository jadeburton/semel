// ClangModuleScan.swift
// SemelClang
//
// What clang's dependency scanner says of one source, as the typed value a scan publishes
// and a preprocessor reads (#276).

import Foundation
import SemelNodeKit

/// The clang modules one source reaches, and the command that builds each: what a
/// `ClangModuleScanner` publishes on `scan`, and what the source's `ClangPreprocessor` asks
/// for builds from.
///
/// A value of its own kind, interned as a `TreeManifest` is, rather than a listing in text:
/// the preprocessor reads fields (B-115). Every path is relative to the sandbox the source
/// was scanned in, which is where the preprocessor places the same files; a file of the SDK
/// or of the toolchain is left out, being a machine fact in every key that reads it.
public struct ClangModuleScan: PolySerializable, Equatable {
    public static let kind: UInt = 65

    /// One module under the importer's settings.
    public struct Module: Codable, Equatable {
        /// The module's name, which is also its `.pcm`'s: `explicit-modules/<Name>.pcm`.
        public let name: String
        /// The module map that defines it: relative below the sandbox, absolute in the SDK or
        /// the toolchain. What an importer reads as text is given it (`-fmodule-map-file=`),
        /// so that a `.pcm` built with `-fmodule-file-home-is-cwd` resolves a relative
        /// `umbrella "."` against the map's folder rather than the importer's working
        /// directory — where the SDK's `libDER` would otherwise claim every header of the
        /// sandbox as a submodule of its own.
        public let moduleMap: String
        /// The canonical `-cc1` command that builds it (`canonicalArguments`).
        public let arguments: [String]
        /// The modules it imports, by name, sorted.
        public let dependencies: [String]
        /// The files below the sandbox it reads, sorted: what its builder is given.
        public let inputFiles: [String]
    }

    /// The modules the source imports directly, by name, sorted: the `-fmodule-file=` of
    /// its preprocess.
    public let imports: [String]
    /// Every module the source reaches, by name.
    public let modules: [Module]
    /// The files below the sandbox the source itself reads as text, sorted.
    public let textualFiles: [String]

    /// The module named `name`.
    func module(named name: String) -> Module? {
        modules.first { $0.name == name }
    }

    // MARK: - Where a module's file goes

    /// The folder every `.pcm` is named under, in every sandbox that builds or loads one: a
    /// module's command names its dependencies there, and records them by those relative
    /// paths, so every sandbox lays them out alike.
    static let moduleFolder = "explicit-modules"

    /// The `.pcm` of the module named `name`.
    static func modulePath(of name: String) -> String {
        "\(moduleFolder)/\(name).pcm"
    }

    /// The module a path under `moduleFolder` is the `.pcm` of; nil for any other path.
    static func moduleName(ofPath path: String) -> String? {
        let prefix = moduleFolder + "/"
        guard path.hasPrefix(prefix), path.hasSuffix(".pcm") else {
            return nil
        }
        let name = path.dropFirst(prefix.count).dropLast(".pcm".count)
        return name.isEmpty || name.contains("/") ? nil : String(name)
    }

    // MARK: - From what the scanner wrote

    /// What `semel-clang-scan` writes: clang's answer with every path below the sandbox
    /// made relative and the context hashes left out.
    struct Raw: Decodable {
        struct Module: Decodable {
            let name: String
            let moduleMap: String
            let arguments: [String]
            let dependencies: [String]
            let files: [String]
        }
        let modules: [Module]
        let imports: [String]
        let files: [String]
    }

    /// The scan in canonical form. `machineRoots` are the folders an absolute path may be
    /// in — the SDK's and the toolchain's — whose files are machine facts in the key; any
    /// other absolute path is a file the build reads and Semel cannot see, and fails the
    /// scan naming it.
    init(raw: Raw, machineRoots: [String]) throws {
        func relative(_ files: [String], module: String?) throws -> [String] {
            var kept = Set<String>()
            for file in files {
                guard file.hasPrefix("/") else {
                    kept.insert(Self.normalised(file))
                    continue
                }
                guard Self.isBelow(file, anyOf: machineRoots) else {
                    throw ClangModuleError.pathOutsideSandbox(path: file, module: module)
                }
            }
            return kept.sorted()
        }
        var names = Set<String>()
        var modules: [Module] = []
        for module in raw.modules {
            guard names.insert(module.name).inserted else {
                throw ClangModuleError.moduleInTwoContexts(name: module.name)
            }
            try Self.checkArgumentPaths(module.arguments, module: module.name, machineRoots: machineRoots)
            let moduleMap = module.moduleMap.hasPrefix("/") ? module.moduleMap : Self.normalised(module.moduleMap)
            if moduleMap.hasPrefix("/"), !Self.isBelow(moduleMap, anyOf: machineRoots) {
                throw ClangModuleError.pathOutsideSandbox(path: moduleMap, module: module.name)
            }
            let inputFiles = try relative(module.files, module: module.name)
            modules.append(Module(name:         module.name,
                                  moduleMap:    moduleMap,
                                  arguments:    Self.canonicalArguments(module.arguments, module: module.name,
                                                                        embedsFiles: !inputFiles.isEmpty),
                                  dependencies: Set(module.dependencies).sorted(),
                                  inputFiles:   inputFiles))
        }
        for module in modules {
            if let unknown = module.dependencies.first(where: { !names.contains($0) }) {
                throw ClangModuleError.dependencyNotScanned(module: module.name, dependency: unknown)
            }
        }
        if let unknown = raw.imports.first(where: { !names.contains($0) }) {
            throw ClangModuleError.dependencyNotScanned(module: nil, dependency: unknown)
        }
        imports           = Set(raw.imports).sorted()
        self.modules      = modules.sorted { $0.name < $1.name }
        textualFiles      = try relative(raw.files, module: nil)
    }

    init(imports: [String], modules: [Module], textualFiles: [String]) {
        self.imports      = imports
        self.modules      = modules
        self.textualFiles = textualFiles
    }

    /// A module's command as its builder runs it: clang's, with every `.pcm` it writes or
    /// loads named `explicit-modules/<Name>.pcm`, `-fmodule-file-home-is-cwd` so that a
    /// dependency is recorded by that relative path rather than by the sandbox's, and the
    /// compilation directories `/semel` (`ToolSandbox.canonicalRootName`). With paths below
    /// the sandbox already relative, which the scanner makes them, the `.pcm` is the same
    /// bytes in every sandbox (the design's finding 6). Everything else clang put there
    /// stays as clang put it.
    ///
    /// `embedsFiles`, for a module that reads files below the sandbox, adds
    /// `-fmodules-embed-all-files`: the `.pcm` carries their text, so a consumer holding
    /// only the `.pcm` files — a compile, which reads preprocessed text — can still show a
    /// diagnostic pointing into one of the module's headers. Without it clang reads the
    /// header to print the note and, not finding it, calls the `.pcm` corrupt. The SDK's
    /// modules read only the SDK, which is where it always is, so they embed nothing.
    static func canonicalArguments(_ arguments: [String], module: String, embedsFiles: Bool) -> [String] {
        let compilationDirectoryFlags = ["-fdebug-compilation-dir", "-fcoverage-compilation-dir"]
        var canonical: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if argument == "-o", index < arguments.count {
                canonical += ["-o", modulePath(of: module)]
                index += 1
                continue
            }
            if compilationDirectoryFlags.contains(argument) {
                index += 1
                continue
            }
            if compilationDirectoryFlags.contains(where: { argument.hasPrefix($0 + "=") })
                || argument == "-fmodule-file-home-is-cwd" || argument == "-fmodules-embed-all-files" {
                continue
            }
            let moduleFilePrefix = "-fmodule-file="
            if argument.hasPrefix(moduleFilePrefix) {
                let value = argument.dropFirst(moduleFilePrefix.count)
                if let equals = value.firstIndex(of: "=") {
                    let named = String(value[..<equals])
                    canonical.append("\(moduleFilePrefix)\(named)=\(modulePath(of: named))")
                    continue
                }
            }
            canonical.append(argument)
        }
        if embedsFiles {
            canonical.append("-fmodules-embed-all-files")
        }
        canonical.append("-fmodule-file-home-is-cwd")
        canonical += compilationDirectoryFlags.map { "\($0)=\(ToolSandbox.canonicalRootName)" }
        return canonical
    }

    /// Every absolute path a command names, outside a `-D` or `-U`'s macro, must be the
    /// machine's: a file anywhere else is read by the build and seen by nothing.
    private static func checkArgumentPaths(_ arguments: [String], module: String, machineRoots: [String]) throws {
        var previous = ""
        for argument in arguments {
            defer { previous = argument }
            guard previous != "-D", previous != "-U", !argument.hasPrefix("-D"), !argument.hasPrefix("-U") else {
                continue
            }
            let path: Substring
            switch true {
            case argument.hasPrefix("/"):
                path = Substring(argument)
            case argument.hasPrefix("-"):
                guard let range = argument.range(of: "=/") else {
                    continue
                }
                path = argument[argument.index(after: range.lowerBound)...]
            default:
                continue
            }
            guard isBelow(String(path), anyOf: machineRoots) else {
                throw ClangModuleError.pathOutsideSandbox(path: String(path), module: module)
            }
        }
    }

    /// `path` without `./` segments, as clang names a file it found through `-I .`.
    static func normalised(_ path: String) -> String {
        Path(path).segments.filter { $0 != "." }.joined(separator: "/")
    }

    static func isBelow(_ path: String, anyOf roots: [String]) -> Bool {
        roots.contains { root in
            !root.isEmpty && (path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/"))
        }
    }

    /// The folders a scan's absolute paths may be in, for an SDK at `sdkPath` and a clang at
    /// `clangPath`: the SDK by the path the configuration names, by its real path and by
    /// every other name its folder has beside it — the platform's `MacOSX.sdk` is a link to
    /// `MacOSX27.2.sdk`, and clang names a framework's module map by either — and the
    /// toolchain the clang is in, by both its paths.
    ///
    /// Read off this machine's disk, and so in the scanner's key as it is read
    /// (`ClangModuleScanner.machineRootsCacheKeyMaterial`): which paths a scan accepts, and
    /// which it publishes, is then a function of what the key holds.
    static func machineRoots(sdkPath: String?, clangPath: String) -> [String] {
        var roots: [String] = []
        if let sdkPath, !sdkPath.isEmpty {
            let resolved = URL(fileURLWithPath: sdkPath).resolvingSymlinksInPath().path
            roots += [sdkPath, resolved]
            let parent = URL(fileURLWithPath: sdkPath).deletingLastPathComponent()
            let siblings = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
            for sibling in siblings.sorted() {
                let siblingPath = parent.appendingPathComponent(sibling).path
                if URL(fileURLWithPath: siblingPath).resolvingSymlinksInPath().path == resolved {
                    roots.append(siblingPath)
                }
            }
        }
        // `<toolchain>/usr/bin/clang`: three folders up is the toolchain.
        let toolchain = URL(fileURLWithPath: clangPath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        roots += [toolchain.path, toolchain.resolvingSymlinksInPath().path]
        return Array(Set(roots)).sorted()
    }
}

// MARK: - Errors

/// What can go wrong between a source's scan and the modules built from it, each naming
/// what to look at.
enum ClangModuleError: Error, CustomStringConvertible, Equatable {
    /// The scan names a file outside the sandbox that is neither the SDK's nor the
    /// toolchain's: a build would read it and no key would hold it.
    case pathOutsideSandbox(path: String, module: String?)
    /// One module name in two contexts under one source: one file of that name cannot be
    /// both.
    case moduleInTwoContexts(name: String)
    /// A module named as a dependency, or as an import, that the scan does not describe.
    case dependencyNotScanned(module: String?, dependency: String)
    /// A file a module reads that the preprocessor placed without a source it can name —
    /// a link of the header map, which the preprocessor makes itself.
    case moduleReadsAFileWithoutASource(module: String, path: String)
    /// A file a module reads that the tree it was placed from no longer holds.
    case fileNotInTree(path: String, under: String)
    /// A path whose links lead on past `steps` of them without reaching a file: a cycle.
    case linksDoNotEnd(path: String, under: String, steps: Int)
    /// A module the scan says imports itself, through `chain`.
    case dependencyCycle(chain: [String])
    /// What the scanner wrote could not be read.
    case scanUnreadable(reason: String)
    /// The clang the configuration names is not a tool on this machine's disk, so the
    /// libclang beside it cannot be found.
    case clangPathUnknown
    /// A builder whose `arguments` property is not a JSON list of strings.
    case argumentsUnreadable(module: String)

    var description: String {
        switch self {
        case .pathOutsideSandbox(let path, let module?):
            return "the module \(module) reads \(path), which is neither the SDK's nor the toolchain's nor an input of the build"
        case .pathOutsideSandbox(let path, nil):
            return "the source reads \(path), which is neither the SDK's nor the toolchain's nor an input of the build"
        case .moduleInTwoContexts(let name):
            return "the module \(name) is reached in two contexts, which one explicit build of it cannot serve"
        case .dependencyNotScanned(let module?, let dependency):
            return "the scan of the module \(module) names \(dependency), which it does not describe"
        case .dependencyNotScanned(nil, let dependency):
            return "the scan names the import \(dependency), which it does not describe"
        case .moduleReadsAFileWithoutASource(let module, let path):
            return "the module \(module) reads \(path), which the preprocessor makes itself and cannot hand to a module build "
                 + "(ISSUE: a header-map link read by a module)"
        case .fileNotInTree(let path, let under):
            return "a module reads \(path), which the tree laid under '\(under)' does not hold"
        case .linksDoNotEnd(let path, let under, let steps):
            return "a module reads \(path), whose links in the tree laid under '\(under)' reach no file within \(steps) steps"
        case .dependencyCycle(let chain):
            return "the scan has a module importing itself: \(chain.joined(separator: " → "))"
        case .scanUnreadable(let reason):
            return "the module scan could not be read: \(reason)"
        case .clangPathUnknown:
            return "the clang the configuration names has no path on this machine, so its libclang cannot be found"
        case .argumentsUnreadable(let module):
            return "the command of the module \(module) is not a list of arguments"
        }
    }
}
