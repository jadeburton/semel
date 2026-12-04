//
//  SwiftCompilerCallGraph.swift
//  SemelSwift
//
//  `callGraph=true`: an index store of the module read into its `SwiftCallGraph` (B-172,
//  the test-nodes design, step 3).
//
//  The store is written by a run of its own, `swiftc -typecheck -index-store-path`, beside
//  the compile and at the same time, never by the compile. A whole-module compile of more
//  than one file cannot write one: Swift 6.4's frontend indexes the first file and stops
//  with `index output filenames do not match input source files`, and what it would take to
//  please it — an output per source — changes what the compile writes. A batch compile
//  could, but a run from an incremental state would index only the files it compiled again.
//  A typecheck reads every source in either mode, writes nothing the compile writes, and
//  leaves the compile's command line, its outputs and its state exactly as they are
//  without the setting. What it costs is a second type-check of the module, on another
//  core while the compile runs.
//
//  The store reaches the node as a tree of stored files after the sandbox has gone; it is
//  laid out again in a folder of this process's and read there. What is published is the
//  graph alone: the store names the sandbox, the time of the run and the absolute paths of
//  the sources, and the graph names none of them, so the same sources in two folders, or on
//  two machines, publish one value.
//
//  The library that reads the store is the toolchain's, beside the swiftc that wrote it,
//  and its bytes key the compile when — and only when — the graph is asked for: a machine
//  fact a key half declares (`toolBinaryCacheKeyMaterial`'s kind), with no line in the
//  machine file, since the machine file names a toolchain by its version and the library
//  is that toolchain's.
//

import Foundation
import SemelDatabaseModels
import SemelNodeKit

extension SwiftCompiler {

    /// What the indexing run is told after the module's language — its name, SDK, target,
    /// language mode and defines — and before its search paths and sources, which are the
    /// compile's own. Whole-module, so the frontend reads every file once; this module's
    /// code and what it names, not the SDK's modules nor the C modules it imports, whose own
    /// indexes would cost time and say nothing the graph keeps.
    static let indexingArguments = ["-typecheck", "-whole-module-optimization",
                                    "-module-cache-path", moduleCachePath,
                                    "-index-store-path", indexStoreFolder,
                                    "-index-ignore-system-modules", "-index-ignore-clang-modules"]

    /// The module's call graph for `callGraph=true`, from the store the indexing run wrote;
    /// the empty file when the configuration does not ask. A run or a store that failed is
    /// the graph's error alone: the compile succeeded, and its object and module stand.
    func callGraph(inputs: SwiftCompilerInputs, tool: ToolRunner,
                   indexRun: Result<SimplifiedToolExecuteResult, Error>?) throws -> NodeValue {
        guard inputs.configuration.callGraph, let indexRun else {
            return .value(try "".intern())
        }
        let moduleName = inputs.configuration.moduleName
        do {
            let run = try indexRun.get()
            guard run.exitCode == 0 else {
                return try run.failureDocument(tool: "swiftc", subject: .target(name: moduleName)).published()
            }
            guard !run.missingOutputFolders.contains(Self.indexStoreFolder) else {
                return try run.wroteNothingDocument(tool: "swiftc", paths: [Self.indexStoreFolder],
                                                    subject: .target(name: moduleName)).published()
            }
            let library = try IndexStoreLibrary.loaded(at: try Self.indexStoreLibraryPath(tool: tool))
            let occurrences = try Self.withIndexStoreLaidOut(run.outputTrees[Self.indexStoreFolder] ?? []) { storePath in
                try library.occurrences(inStoreAt: storePath, module: moduleName)
            }
            let modulesFolders = Self.providedModuleFolders(sdkPath: resolveSDKPath(sdk: inputs.configuration.sdk),
                                                            compilerPath: (tool as? LocalFileSystemTool)?.toolPath)
            let graph = SwiftCallGraph(module: moduleName, occurrences: occurrences)
                .withSDKModules { Self.isProvided(module: $0, in: modulesFolders) }
            return .value(try graph.toJSON().intern())
        } catch {
            if error is UnrecoverableError {
                throw error
            }
            return try ErrorDocument.thrown(error, subject: .target(name: moduleName)).published()
        }
    }

    /// The folders a module the SDK or the toolchain provides is found in: the SDK's
    /// frameworks and Swift modules, the platform's testing frameworks, and the toolchain's
    /// own Swift modules for the Mac. What they hold is part of the compile's key already,
    /// through the SDK's and the compiler's fingerprints.
    static func providedModuleFolders(sdkPath: String?, compilerPath: String?) -> [URL] {
        var folders: [URL] = []
        if let sdkPath {
            let sdk = URL(fileURLWithPath: sdkPath)
            folders += ["System/Library/Frameworks", "System/Library/SubFrameworks", "usr/lib/swift"].map {
                sdk.appendingPathComponent($0)
            }
            folders += testingSearchPaths(sdkPath: sdkPath).map { URL(fileURLWithPath: $0.folder) }
        }
        if let compilerPath {
            let toolchainUsr = URL(fileURLWithPath: compilerPath).deletingLastPathComponent().deletingLastPathComponent()
            folders.append(toolchainUsr.appendingPathComponent("lib/swift/\(testPlatformFolder)"))
        }
        return folders
    }

    /// The toolchain's folder of Swift modules for the platform tests run on.
    private static let testPlatformFolder = "macosx"

    /// Whether `module` is a framework, a Swift module or a module interface in one of
    /// `folders`: `Foundation.framework`, `Swift.swiftmodule`, `os.swiftinterface`.
    static func isProvided(module: String, in folders: [URL]) -> Bool {
        let names = ["\(module).framework", "\(module).swiftmodule", "\(module).swiftinterface"]
        return folders.contains { folder in
            names.contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
        }
    }

    /// The libIndexStore beside the compiler `tool` runs.
    static func indexStoreLibraryPath(tool: ToolRunner) throws -> String {
        guard let localTool = tool as? LocalFileSystemTool else {
            throw SwiftIndexStoreError.compilerPathUnknown(tool: "swiftc")
        }
        return IndexStoreLibrary.path(besideCompilerAt: localTool.toolPath)
    }

    /// Runs `body` with the store's files laid out under a fresh folder, which is removed
    /// after. A link in the store — the index writes none — is left out.
    private static func withIndexStoreLaidOut<Result>(_ entries: [TreeManifestEntry],
                                                      _ body: (String) throws -> Result) throws -> Result {
        let fileManager = FileManager.default
        let folder = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                         appropriateFor: fileManager.temporaryDirectory, create: true)
        defer { try? fileManager.removeItem(at: folder) }
        for entry in entries {
            guard case .file(let hash, _) = entry.content else {
                continue
            }
            let destination = folder.appendingPathComponent(entry.path)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DataObjectStore.shared.project(hash: hash, to: destination)
        }
        return try body(folder.path)
    }

    /// The fingerprint of the libIndexStore a `callGraph=true` compile reads its store with,
    /// a line of its key; nil when the configuration does not ask, or names a compiler this
    /// machine has not, or one whose library cannot be read — failing open, as the
    /// compiler's own fingerprint does.
    static func indexStoreCacheKeyMaterial(configuration properties: [String: String]) -> String? {
        guard properties[SwiftCompilerConfiguration.callGraphKey] == "true",
              let identity = ToolDescriptor.Identity(properties: properties),
              let descriptor = ToolRunnerRegistry.instance.registeredDescriptor(matching: identity),
              let tool = try? ToolRunnerRegistry.instance.tool(descriptor: descriptor,
                                                               namespace: SwiftCompilerConfiguration.settingNamespace),
              let libraryPath = try? indexStoreLibraryPath(tool: tool),
              let fingerprint = toolBinaryFingerprint(ofFileAt: libraryPath) else {
            return nil
        }
        return "indexStore=\(fingerprint)"
    }
}

/// The indexing run, started when it is made and run on another thread while the compile
/// runs on this one.
final class SwiftIndexRun {
    private let finished = DispatchGroup()
    private let lock = NSLock()
    private var outcome: Result<SimplifiedToolExecuteResult, Error>?

    init(tool: ToolRunner, arguments: [String], environment: [String: String], inputFiles: [FileNameAndContent]) {
        finished.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let ran = Result {
                try tool.execute(arguments: arguments, environment: environment, inputFiles: inputFiles,
                                 expectedOutputFileNames: [], expectedOutputFolders: [SwiftCompiler.indexStoreFolder])
            }
            lock.withLock { outcome = ran }
            finished.leave()
        }
    }

    func wait() {
        finished.wait()
    }

    /// What the run ended with, once it has.
    func result() -> Result<SimplifiedToolExecuteResult, Error> {
        finished.wait()
        return lock.withLock {
            outcome ?? .failure(SwiftIndexStoreError.storeUnreadable(item: "the indexing run", reason: "it ended with no result"))
        }
    }
}
