// SwiftModuleScan.swift
// SemelSwift
//
// What `swiftc -scan-dependencies` says of one module's compile, as the typed value a scan
// publishes and the compile reads (#276, milestone 3).

import Foundation
import SemelNodeKit

/// The clang modules one Swift module's compile reaches, in the Swift importer's context, and
/// the command that builds each: what a `SwiftModuleScanner` publishes on `scan`, and what
/// the module's `SwiftCompiler` asks for builds from.
///
/// The Swift importer's modules are not the Objective-C preprocessor's: swiftc builds them
/// under options of its own — the importer's language, its API notes, `-fmodule-format=obj`
/// — so their commands, and their `.pcm` files, differ from a `ClangModuleScan`'s for the same
/// module (the design's finding 10). A value of its own kind, interned as a `TreeManifest`
/// is, rather than a listing in text: the compile reads fields (B-115). Every path is
/// relative to the sandbox the module was scanned in, which is where the compile places the
/// same files; a file of the SDK or of the toolchain is left out, being a machine fact in
/// every key that reads it.
public struct SwiftModuleScan: PolySerializable, Equatable {
    public static let kind: UInt = 69

    /// One clang module under the importer's settings.
    public struct Module: Codable, Equatable {
        /// The module's name, which is also its `.pcm`'s: `explicit-modules/<Name>.pcm`.
        public let name: String
        /// The module map that defines it: relative below the sandbox, absolute in the SDK or
        /// the toolchain.
        public let moduleMap: String
        /// The canonical `swift-frontend -emit-pcm` command that builds it
        /// (`canonicalArguments`).
        public let arguments: [String]
        /// The clang modules it imports, by name, sorted.
        public let dependencies: [String]
        /// The files below the sandbox it reads, sorted: what its builder is given.
        public let inputFiles: [String]
    }

    /// The SDK the module was scanned against, which every command names: in the scanner's
    /// key by its path, and read from here by the compile for its builders' key.
    public let sdkPath: String
    /// Every clang module the compile reaches, sorted by name.
    public let modules: [Module]
    /// The Swift modules the compile would build from a textual interface, having no
    /// compiled module to load instead, sorted: a compile that has any stays implicit
    /// (`SwiftCompiler.explicitModules`).
    public let interfaceModules: [String]

    /// The module named `name`.
    func module(named name: String) -> Module? {
        modules.first { $0.name == name }
    }

    /// The modules no other module here imports, sorted: their builders' closures together
    /// are every module of the scan, so the compile asks for these alone.
    var roots: [String] {
        let imported = Set(modules.flatMap(\.dependencies))
        return modules.map(\.name).filter { !imported.contains($0) }
    }

    // MARK: - Where a module's file goes

    /// The folder every `.pcm` is named under, in every sandbox that builds or loads one: a
    /// module's command names its dependencies there, and records them by those relative
    /// paths, so every sandbox lays them out alike. The name the preprocessor's modules use
    /// too; a compile holds the one context or the other, never both.
    static let moduleFolder = "explicit-modules"

    /// The `.pcm` of the module named `name`.
    static func modulePath(of name: String) -> String {
        "\(moduleFolder)/\(name).pcm"
    }

    init(sdkPath: String, modules: [Module], interfaceModules: [String]) {
        self.sdkPath          = sdkPath
        self.modules          = modules
        self.interfaceModules = interfaceModules
    }

    // MARK: - From what swiftc wrote

    /// What `swiftc -scan-dependencies` writes: `modules` alternates a module's identity —
    /// `{"clang": "B"}`, `{"swift": "Foundation"}` — with what the scan found of it.
    struct Raw: Decodable {
        struct Identity: Decodable {
            let swift: String?
            let clang: String?
        }
        struct Clang: Decodable {
            let moduleMapPath: String
            let commandLine: [String]
        }
        struct Swift: Decodable {
            let moduleInterfacePath: String?
            let compiledModuleCandidates: [String]?
        }
        struct Details: Decodable {
            let clang: Clang?
            let swift: Swift?
        }
        /// An entry of `modules`: an identity has `swift` or `clang`; what was found of a
        /// module has the rest.
        struct Entry: Decodable {
            let swift: String?
            let clang: String?
            let sourceFiles: [String]?
            let directDependencies: [Identity]?
            let details: Details?
        }
        let mainModuleName: String
        let modules: [Entry]
    }

    /// The scan in canonical form. `sandboxPaths` are the names of the folder the scan ran
    /// in, whose paths become relative; `machineRoots` are the folders an absolute path may
    /// be in — the SDK's, the toolchain's and the platform's — whose files are machine facts
    /// in the key; any other absolute path is a file the build reads and Semel cannot see,
    /// and fails the scan naming it.
    init(raw: Raw, sdkPath: String, sandboxPaths: [String], machineRoots: [String]) throws {
        guard raw.modules.count % 2 == 0 else {
            throw SwiftModuleError.scanUnreadable(reason: "an identity without what was found of it")
        }
        // Longest first: `/private/var/…/` before the `/var/…/` it ends with.
        let prefixes = sandboxPaths.filter { !$0.isEmpty }.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
            .sorted { $0.count > $1.count }
        // A path, or an argument naming one after its flag — `-fmodule-map-file=<sandbox>/…`.
        func relativised(_ text: String) -> String {
            prefixes.reduce(text) { $0.replacingOccurrences(of: $1, with: "") }
        }
        func relative(_ files: [String], module: String?) throws -> [String] {
            var kept = Set<String>()
            for file in files.map(relativised) {
                guard file.hasPrefix("/") else {
                    kept.insert(Self.normalised(file))
                    continue
                }
                guard Self.isBelow(file, anyOf: machineRoots) else {
                    throw SwiftModuleError.pathOutsideSandbox(path: file, module: module)
                }
            }
            return kept.sorted()
        }

        var modules: [Module] = []
        var names = Set<String>()
        var interfaceModules = Set<String>()
        for index in stride(from: 0, to: raw.modules.count, by: 2) {
            let identity = raw.modules[index]
            let found = raw.modules[index + 1]
            if let swiftName = identity.swift, swiftName != raw.mainModuleName,
               let swift = found.details?.swift, swift.moduleInterfacePath != nil,
               (swift.compiledModuleCandidates ?? []).isEmpty {
                interfaceModules.insert(swiftName)
            }
            guard let name = identity.clang else {
                continue
            }
            guard let clang = found.details?.clang else {
                throw SwiftModuleError.scanUnreadable(reason: "the clang module \(name) has no command")
            }
            guard names.insert(name).inserted else {
                throw SwiftModuleError.moduleInTwoContexts(name: name)
            }
            let moduleMap = relativised(clang.moduleMapPath)
            if moduleMap.hasPrefix("/"), !Self.isBelow(moduleMap, anyOf: machineRoots) {
                throw SwiftModuleError.pathOutsideSandbox(path: moduleMap, module: name)
            }
            let inputFiles = try relative(found.sourceFiles ?? [], module: name)
            let arguments = Self.canonicalArguments(clang.commandLine.map(relativised), module: name,
                                                    embedsFiles: !inputFiles.isEmpty)
            try Self.checkArgumentPaths(arguments, module: name, machineRoots: machineRoots)
            modules.append(Module(name:         name,
                                  moduleMap:    moduleMap.hasPrefix("/") ? moduleMap : Self.normalised(moduleMap),
                                  arguments:    arguments,
                                  dependencies: Set((found.directDependencies ?? []).compactMap(\.clang)).sorted(),
                                  inputFiles:   inputFiles))
        }
        for module in modules {
            if let unknown = module.dependencies.first(where: { !names.contains($0) }) {
                throw SwiftModuleError.dependencyNotScanned(module: module.name, dependency: unknown)
            }
        }
        self.sdkPath          = sdkPath
        self.modules          = try Self.givenTheMachinesMaps(modules).sorted { $0.name < $1.name }
        self.interfaceModules = interfaceModules.sorted()
    }

    /// A module's command as its builder runs it: swiftc's, with paths below the sandbox
    /// already relative, every `.pcm` it writes or loads named `explicit-modules/<Name>.pcm`,
    /// no `-working-directory` (the builder's is its sandbox), `-fmodule-file-home-is-cwd`
    /// so that a dependency is recorded by that relative path rather than by the sandbox's,
    /// and the compilation directories `/semel` (`ToolSandbox.canonicalRootName`). The
    /// `.pcm` is then the same bytes in every sandbox, measured as the preprocessor's are
    /// (the design's finding 6). Everything else swiftc put there stays as it put it.
    ///
    /// `embedsFiles`, for a module that reads files below the sandbox, adds
    /// `-fmodules-embed-all-files`, as the preprocessor's modules do: a `.pcm` that carries
    /// its headers' text reads them from itself, whatever the sandbox loading it holds.
    static func canonicalArguments(_ arguments: [String], module: String, embedsFiles: Bool) -> [String] {
        let dropped = ["-fmodule-file-home-is-cwd", "-fmodules-embed-all-files"]
        let compilationDirectoryFlags = ["-fdebug-compilation-dir", "-fcoverage-compilation-dir"]
        var canonical: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            let next = index + 1 < arguments.count ? arguments[index + 1] : nil
            if argument == "-Xcc", let next {
                // `-Xcc -working-directory -Xcc <folder>`, and a compilation directory given
                // in two arguments: the flag and its value both go.
                if next == "-working-directory" || compilationDirectoryFlags.contains(next) {
                    index += 4
                    continue
                }
                if dropped.contains(next) || compilationDirectoryFlags.contains(where: { next.hasPrefix($0 + "=") }) {
                    index += 2
                    continue
                }
            }
            if argument == "-o", next != nil {
                canonical += ["-o", modulePath(of: module)]
                index += 2
                continue
            }
            index += 1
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
            canonical += ["-Xcc", "-fmodules-embed-all-files"]
        }
        canonical += ["-Xcc", "-fmodule-file-home-is-cwd"]
        for flag in compilationDirectoryFlags {
            canonical += ["-Xcc", "\(flag)=\(ToolSandbox.canonicalRootName)"]
        }
        return canonical
    }

    /// Each module's command with `-Xcc -fmodule-map-file=` for the map of every SDK or
    /// toolchain module below it that it does not name already, sorted. A `.pcm` built with
    /// `-fmodule-file-home-is-cwd` resolves a relative `umbrella "."` — the SDK's `libDER`
    /// has one — against the working directory of whatever loads it, unless that build was
    /// given the map: then `libDER`, loaded below Foundation, claims every header of the
    /// sandbox, and a package module's `#import "../OKOwner.h"` fails asking for a `libDER`
    /// nobody gave it. The compile is given every map for the same reason
    /// (`SwiftCompiler.ExplicitModules`), as the preprocessor is. A map below the sandbox
    /// is relative already, and needs nothing.
    private static func givenTheMachinesMaps(_ modules: [Module]) throws -> [Module] {
        let byName = Dictionary(modules.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var below: [String: Set<String>] = [:]
        var visiting: [String] = []
        func closure(of name: String) throws -> Set<String> {
            if let known = below[name] {
                return known
            }
            if let start = visiting.firstIndex(of: name) {
                throw SwiftModuleError.dependencyCycle(chain: Array(visiting[start...]) + [name])
            }
            visiting.append(name)
            defer { visiting.removeLast() }
            var reached = Set<String>()
            for dependency in byName[name]?.dependencies ?? [] {
                reached.insert(dependency)
                reached.formUnion(try closure(of: dependency))
            }
            below[name] = reached
            return reached
        }
        return try modules.map { module in
            let named = Set(module.arguments)
            var arguments = module.arguments
            let maps = Set(try closure(of: module.name).compactMap { byName[$0]?.moduleMap }.filter { $0.hasPrefix("/") })
            for map in maps.sorted() where !named.contains("-fmodule-map-file=\(map)") {
                arguments += ["-Xcc", "-fmodule-map-file=\(map)"]
            }
            return Module(name: module.name, moduleMap: module.moduleMap, arguments: arguments,
                          dependencies: module.dependencies, inputFiles: module.inputFiles)
        }
    }

    /// Every absolute path a command names, outside a `-D` or `-U`'s macro, must be the
    /// machine's: a file anywhere else is read by the build and seen by nothing. `-Xcc`
    /// passes the argument after it on, so it is no argument of its own here.
    private static func checkArgumentPaths(_ arguments: [String], module: String, machineRoots: [String]) throws {
        var previous = ""
        for argument in arguments where argument != "-Xcc" {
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
            // The name a tool is told for the sandbox, which names no folder of the machine.
            guard path != ToolSandbox.canonicalRootName else {
                continue
            }
            // A macro plugin is named `<library>#<server>#<module>`, each a machine path.
            for part in path.split(separator: "#") where part.hasPrefix("/") {
                guard isBelow(String(part), anyOf: machineRoots) else {
                    throw SwiftModuleError.pathOutsideSandbox(path: String(part), module: module)
                }
            }
        }
    }

    /// `path` without `.` segments, each `..` taking the segment before it: swiftc names a
    /// header a module map reaches as `header "../OKOwner.h"` by
    /// `modules/ObjCKit/include/../OKOwner.h`, which is the file the compile placed at
    /// `modules/ObjCKit/OKOwner.h`. Read as the sandbox lays it out, where each folder on
    /// such a path is a folder and not a link; a `..` above the sandbox is kept, and names
    /// nothing the compile placed.
    static func normalised(_ path: String) -> String {
        var segments: [String] = []
        for segment in Path(path).segments where segment != "." {
            if segment == "..", let last = segments.last, last != ".." {
                segments.removeLast()
                continue
            }
            segments.append(segment)
        }
        return segments.joined(separator: "/")
    }

    static func isBelow(_ path: String, anyOf roots: [String]) -> Bool {
        roots.contains { root in
            !root.isEmpty && (path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/"))
        }
    }

    /// The folders a scan's absolute paths may be in, for an SDK at `sdkPath` and a swiftc
    /// at `swiftcPath`, each by both its paths: the SDK by every name it has
    /// (`sdkPathNames`), whose contents the SDK's fingerprint covers; the toolchain the
    /// swiftc is in; and of the SDK's platform, only what the swiftc's own fingerprint
    /// covers (`SwiftCompilerPlugins`: its plugins and the testing modules a package's
    /// compile searches) — and only when that platform is one the fingerprint walks, the
    /// one beside the toolchain. A file elsewhere in the platform's `Developer` folder is
    /// in no key, so a scan naming one fails naming it rather than publish what a changed
    /// header would not move.
    ///
    /// Read off this machine's disk, and so in the scanner's key as it is read
    /// (`SwiftModuleScanner.machineRootsCacheKeyMaterial`): which paths a scan accepts, and
    /// which it publishes, is then a function of what the key holds.
    static func machineRoots(sdkPath: String, swiftcPath: String) -> [String] {
        var roots = sdkPathNames(sdkPath: sdkPath)
        // `<toolchain>/usr/bin/swiftc`: three folders up is the toolchain.
        let toolchain = URL(fileURLWithPath: swiftcPath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        roots += [toolchain.path, toolchain.resolvingSymlinksInPath().path]
        if !sdkPath.isEmpty, let platforms = SwiftCompilerPlugins.platformsFolder(besideToolchain: toolchain) {
            // `<platform>/Developer/SDKs/<name>.sdk`: three folders up is the platform.
            let platform = URL(fileURLWithPath: sdkPath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
            let walked = platforms.resolvingSymlinksInPath().standardizedFileURL.path
            if platform.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == walked {
                for relative in SwiftCompilerPlugins.platformPaths + SwiftCompilerPlugins.testingPaths {
                    let folder = platform.appendingPathComponent(relative)
                    roots += [folder.path, folder.resolvingSymlinksInPath().path]
                }
            }
        }
        return Array(Set(roots)).sorted()
    }
}

// MARK: - Errors

extension SwiftModuleError {
    /// The shared subset's failure (`TreeManifest.entries(reaching:under:)`) as this
    /// package's, so a report classifies it with the module build it stopped.
    init(_ subset: TreeManifest.SubsetError) {
        switch subset {
        case .fileNotInTree(let path, let under):
            self = .fileNotInTree(path: path, under: under)
        case .linksDoNotEnd(let path, let under, let steps):
            self = .linksDoNotEnd(path: path, under: under, steps: steps)
        }
    }
}

/// What can go wrong between a module's scan and the clang modules built from it, each
/// naming what to look at.
enum SwiftModuleError: Error, CustomStringConvertible, Equatable {
    /// The scan names a file outside the sandbox that is neither the SDK's nor the
    /// toolchain's: a build would read it and no key would hold it.
    case pathOutsideSandbox(path: String, module: String?)
    /// One module name in two contexts under one compile: one file of that name cannot be
    /// both.
    case moduleInTwoContexts(name: String)
    /// A module named as a dependency that the scan does not describe.
    case dependencyNotScanned(module: String?, dependency: String)
    /// A file a module reads that the compile placed without a source it can name.
    case moduleReadsAFileWithoutASource(module: String, path: String)
    /// A file a module reads that the tree it was placed from no longer holds.
    case fileNotInTree(path: String, under: String)
    /// A path whose links lead on past `steps` of them without reaching a file: a cycle.
    case linksDoNotEnd(path: String, under: String, steps: Int)
    /// A module the scan says imports itself, through `chain`.
    case dependencyCycle(chain: [String])
    /// What swiftc wrote could not be read.
    case scanUnreadable(reason: String)
    /// The swiftc the configuration names is not a tool on this machine's disk, so the
    /// folders its scan may name cannot be found.
    case swiftcPathUnknown
    /// A builder whose `arguments` property is not a JSON list of strings.
    case argumentsUnreadable(module: String)

    var description: String {
        switch self {
        case .pathOutsideSandbox(let path, let module?):
            return "the module \(module) reads \(path), which is neither the SDK's nor the toolchain's nor an input of the build"
        case .pathOutsideSandbox(let path, nil):
            return "the compile reads \(path), which is neither the SDK's nor the toolchain's nor an input of the build"
        case .moduleInTwoContexts(let name):
            return "the module \(name) is reached in two contexts, which one explicit build of it cannot serve"
        case .dependencyNotScanned(let module?, let dependency):
            return "the scan of the module \(module) names \(dependency), which it does not describe"
        case .dependencyNotScanned(nil, let dependency):
            return "the scan names the module \(dependency), which it does not describe"
        case .moduleReadsAFileWithoutASource(let module, let path):
            return "the module \(module) reads \(path), which the compile placed from nothing it can hand to a module build"
        case .fileNotInTree(let path, let under):
            return TreeManifest.SubsetError.fileNotInTree(path: path, under: under).description
        case .linksDoNotEnd(let path, let under, let steps):
            return TreeManifest.SubsetError.linksDoNotEnd(path: path, under: under, steps: steps).description
        case .dependencyCycle(let chain):
            return "the scan has a module importing itself: \(chain.joined(separator: " → "))"
        case .scanUnreadable(let reason):
            return "the module scan could not be read: \(reason)"
        case .swiftcPathUnknown:
            return "the swiftc the configuration names has no path on this machine, so the folders its scan may name cannot be found"
        case .argumentsUnreadable(let module):
            return "the command of the module \(module) is not a list of arguments"
        }
    }
}
