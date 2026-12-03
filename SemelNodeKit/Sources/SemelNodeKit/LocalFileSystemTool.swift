//
//  LocalFileSystemTool.swift
//  SemelNodeKit
//

import Foundation
import SemelDatabaseModels

/// Runs a tool that lives in the local filesystem (e.g. /usr/bin/clang) inside a
/// temporary sandbox directory so that the tool cannot accidentally read files
/// that were not explicitly passed in as inputs.
///
/// Input files are populated via `DataObjectStore.project(hash:to:)`, which uses
/// an APFS copy-on-write clone (essentially free) when available.
/// All input bytes must already be stored in `DataObjectStore` before calling
/// `execute` — `FileNameAndContent` carries only the path and the hash. Output files
/// go the same way in reverse: `DataObjectStore.store(fileAt:)` hashes each one where
/// the tool left it and clones it into the store, so a tool's output never passes
/// through this process's memory (B-116).
///
/// The tool's environment is made, never inherited: a fixed `PATH`, `HOME` and `TMPDIR` in
/// the sandbox, and `DEVELOPER_DIR` naming the developer folder tool discovery found the
/// tools in. A tool that runs a `/usr/bin` shim — flex runs `m4`, `swift package` runs
/// `xcrun` for the SDK it compiles a manifest against — resolves it through that folder,
/// so it reaches the Xcode the discovered tools belong to and not whichever one
/// `xcode-select` names. The folder enters no cache key: what a shim reaches is a binary
/// of the discovered toolchain, and the descriptor's fingerprint names those bytes,
/// where a path in a key would only keep two machines with Xcode in two places apart.
public class LocalFileSystemTool: ToolRunner {
    private let localPath: String
    private let developerDirectory: String?

    /// The binary this runner runs, as discovery located it: for a node that reads a file
    /// the toolchain keeps beside its tool — the Swift compiler's libIndexStore (B-172) —
    /// and keys its run by that file's bytes.
    public var toolPath: String { localPath }

    /// A runner for the tool at `localPath`, given the developer folder this machine's
    /// tools were discovered in (`MachineQuery.developerDirectory`).
    public convenience init(localPath: String) throws {
        try self.init(localPath: localPath, developerDirectory: MachineQuery.developerDirectory)
    }

    /// A runner for the tool at `localPath`, given `developerDirectory` as `DEVELOPER_DIR`,
    /// or none when it is nil.
    public init(localPath: String, developerDirectory: String?) throws {
        self.localPath          = localPath
        self.developerDirectory = developerDirectory

        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false

        guard fileManager.fileExists(atPath: localPath, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw LocalFileSystemToolError.toolNotFound(path: localPath)
        }

        guard fileManager.isExecutableFile(atPath: localPath) else {
            throw LocalFileSystemToolError.toolNotExecutable(path: localPath)
        }
    }

    public func execute(arguments: [String],
                        environment: [String: String],
                        inputFiles: [FileNameAndContent],
                        expectedOutputFileNames: [String],
                        expectedOutputFolders: [String],
                        output: ToolOutput) throws -> ToolExecuteResult {

        let fileManager = FileManager.default

        // 1. Create a temporary sandbox directory.
        let sandboxPath: String
        let canonicalSandboxPath: String
        do {
            let sandboxURL = try fileManager.url(for: .itemReplacementDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: fileManager.temporaryDirectory,
                                                 create: true)
            sandboxPath = sandboxURL.path
            // On macOS, /var is a symlink to /private/var. Tools like SPM call
            // realpath() internally and write /private/var/... in their output
            // even when the process ran in /var/.... Normalise the path here so
            // callers can match against those output paths.
            canonicalSandboxPath = sandboxPath.hasPrefix("/var/") ? "/private" + sandboxPath : sandboxPath
        } catch {
            throw SandboxCreationError(underlying: error)
        }

        defer { try? fileManager.removeItem(atPath: sandboxPath) }

        // 2. Populate input files in the sandbox via DataObjectStore (APFS clone).
        for inputFile in inputFiles {

            let destinationURL = Foundation.URL(fileURLWithPath: sandboxPath).appendingPathComponent(inputFile.filePath)
            let containingDirectory = destinationURL.deletingLastPathComponent().path

            do {
                if !fileManager.fileExists(atPath: containingDirectory) {
                    try fileManager.createDirectory(atPath: containingDirectory,
                                                    withIntermediateDirectories: true)
                }

                if let linkTarget = inputFile.symbolicLinkTarget {
                    try fileManager.createSymbolicLink(atPath: destinationURL.path, withDestinationPath: linkTarget)
                    continue
                }

                // Throws if not found.
                try DataObjectStore.shared.project(hash: inputFile.hash, to: destinationURL)
                if let mode = inputFile.mode {
                    try fileManager.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: destinationURL.path)
                }
                // The clone's own time, not the stored object's, which it shares no inode with.
                if inputFile.isLaidAsNew {
                    try fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: destinationURL.path)
                }

            } catch {
                throw LocalFileSystemToolError.failedToWriteInputFile(fileName: inputFile.filePath,
                                                               underlying: error)
            }
        }

        // An expected output folder exists when the tool runs: `actool --compile <dir>`
        // and its kind write into a directory they do not create.
        for folder in expectedOutputFolders {
            let folderURL = Foundation.URL(fileURLWithPath: sandboxPath).appendingPathComponent(folder)
            do {
                try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
            } catch {
                throw SandboxCreationError(underlying: error)
            }
        }

        // 3. Configure and launch the process.
        // A stable alias of the sandbox, when the node names one (`ToolSandbox.stableAliasToken`):
        // a link pointed at this sandbox for the run, and taken away after it.
        var alias: String?
        if let name = environment[ToolSandbox.stableAliasNameKey], !name.isEmpty, !name.contains("/") {
            let link = ToolSandbox.stableAliasFolder.appendingPathComponent(name)
            try? fileManager.createDirectory(at: ToolSandbox.stableAliasFolder, withIntermediateDirectories: true)
            try? fileManager.removeItem(at: link)
            do {
                try fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: canonicalSandboxPath)
                alias = link.path
            } catch {
                throw SandboxCreationError(underlying: error)
            }
        }
        defer {
            if let alias {
                try? fileManager.removeItem(atPath: alias)
            }
        }
        let aliased = { (value: String) -> String in
            alias.map { value.replacingOccurrences(of: ToolSandbox.stableAliasToken, with: $0) } ?? value
        }

        let process = Foundation.Process()
        process.currentDirectoryURL = Foundation.URL(fileURLWithPath: sandboxPath)
        if environment[ToolSandbox.confinementKey] == "true" {
            process.executableURL = Foundation.URL(fileURLWithPath: try ToolSandbox.confiningProgram())
            let userFolders = ToolSandbox.userWritableFolders
            process.arguments = ["-p", ToolSandbox.confinementProfile, "-D", "SANDBOX=\(canonicalSandboxPath)",
                                 "-D", "USER_TEMP=\(userFolders.temporary)", "-D", "USER_CACHE=\(userFolders.cache)", localPath]
                              + arguments.map(aliased)
        } else {
            process.executableURL = Foundation.URL(fileURLWithPath: localPath)
            process.arguments = arguments.map(aliased)
        }

        var processEnvironment: [String: String] = [
            "PATH":   "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME":   sandboxPath,
            "TMPDIR": sandboxPath,
        ]
        if let developerDirectory {
            processEnvironment["DEVELOPER_DIR"] = developerDirectory
        }

        // A value may name the sandbox by `ToolSandbox.realRootToken`, for a tool that can
        // only be told to record `/semel` by naming the folder it would record instead.
        for (key, value) in environment where key != ToolSandbox.stableAliasNameKey && key != ToolSandbox.confinementKey {
            processEnvironment[key] = aliased(value.replacingOccurrences(of: ToolSandbox.realRootToken, with: canonicalSandboxPath))
        }

        process.environment = processEnvironment

        // The tool's stdout and stderr go to files in the sandbox, not pipes. Pipes need a
        // reader per stream draining while the tool runs, and an EOF that only arrives
        // once every copy of the write end is closed — the parent's, which Foundation is
        // expected to close on launch, and any a concurrently spawned sibling inherited.
        // Tools launch from many threads at once (phase 1 runs every ready node
        // concurrently), and the first IceCubes build — 86 ready nodes, eleven tools at
        // once — hung with every tool exited, dozens of pipe descriptors still open in the
        // parent, and every thread waiting in readDataToEndOfFile. A file has no such
        // lifetime: the tool writes it, exits, and it is read whole. The sandbox is the
        // tool's working directory and is deleted afterwards, so nothing leaks.
        let stdoutURL = Foundation.URL(fileURLWithPath: sandboxPath).appendingPathComponent(".semel-stdout")
        let stderrURL = Foundation.URL(fileURLWithPath: sandboxPath).appendingPathComponent(".semel-stderr")
        guard fileManager.createFile(atPath: stdoutURL.path, contents: nil),
              fileManager.createFile(atPath: stderrURL.path, contents: nil),
              let stdoutHandle = Foundation.FileHandle(forWritingAtPath: stdoutURL.path),
              let stderrHandle = Foundation.FileHandle(forWritingAtPath: stderrURL.path) else {
            throw SandboxCreationError(underlying: LocalFileSystemToolError.failedToWriteInputFile(
                fileName: stdoutURL.lastPathComponent,
                underlying: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))))
        }
        process.standardOutput = stdoutHandle
        process.standardError  = stderrHandle

        // One of the machine's slots for as long as the tool runs, shared with every other
        // engine of this user (`MachineSlots`).
        let slot = MachineSlots.take()
        do { try process.run() } catch {
            slot?.release()
            throw LocalFileSystemToolError.processLaunchFailed(underlying: error)
        }

        process.waitUntilExit()
        slot?.release()
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let stdoutData = fileManager.contents(atPath: stdoutURL.path) ?? Foundation.Data()
        let stderrData = fileManager.contents(atPath: stderrURL.path) ?? Foundation.Data()

        let exitCode = process.terminationStatus

        // 5. Forward stdout and stderr to ToolOutput. Decoded with what is not UTF-8
        // replaced: a tool whose processes write one stream at once — the Swift driver's
        // frontends — can split a character between two writes, and a strict decode would
        // drop the whole stream, diagnostics with it.
        let stdoutText = String(decoding: stdoutData, as: UTF8.self)
        if !stdoutText.isEmpty {
            output.logMessage(stdoutText)
        }

        let stderrText = String(decoding: stderrData, as: UTF8.self)
        if !stderrText.isEmpty {
            output.logError(stderrText)
        }

        // 6. Store each expected output file straight from the sandbox — hashed mapped,
        // cloned into the store, never read into memory (B-116) — and forward its hash. A
        // file the tool did not write is a fact on the result, not a line in its log.
        var missingOutputFiles: [String] = []
        for expectedOutputFileName in expectedOutputFileNames {
            let outputFileURL = Foundation.URL(fileURLWithPath: sandboxPath)
                .appendingPathComponent(expectedOutputFileName)
            guard fileManager.fileExists(atPath: outputFileURL.path) else {
                missingOutputFiles.append(expectedOutputFileName)
                continue
            }
            output.write(expectedOutputFileName, try DataObjectStore.shared.store(fileAt: outputFileURL))
        }

        // 7. Read back every file and link of each expected output folder. Sorted, so the
        // tree a node builds from them is the same value however the file system
        // enumerates. The enumerator does not descend through a link, so what a link names
        // is read where it is, and the link is read as the link it is.
        var missingOutputFolders: [String] = []
        for folder in expectedOutputFolders {
            let folderURL = Foundation.URL(fileURLWithPath: sandboxPath).appendingPathComponent(folder)
            var isDirectory: ObjCBool = false
            let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
            guard fileManager.fileExists(atPath: folderURL.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  let enumerator = fileManager.enumerator(at: folderURL, includingPropertiesForKeys: keys) else {
                missingOutputFolders.append(folder)
                continue
            }
            let itemURLs = (enumerator.allObjects as? [Foundation.URL] ?? []).sorted { $0.path < $1.path }
            let prefix = folderURL.standardizedFileURL.path + "/"
            for itemURL in itemURLs {
                guard let values = try? itemURL.resourceValues(forKeys: Set(keys)) else {
                    continue
                }
                let relativePath = String(itemURL.standardizedFileURL.path.dropFirst(prefix.count))
                if values.isSymbolicLink == true {
                    let target = try fileManager.destinationOfSymbolicLink(atPath: itemURL.path)
                    output.writeTreeLink(folder, relativePath, target)
                    continue
                }
                guard values.isRegularFile == true else {
                    continue
                }
                let permissions  = (try? fileManager.attributesOfItem(atPath: itemURL.path))?[.posixPermissions] as? NSNumber
                let mode         = permissions.map { UInt16(truncatingIfNeeded: $0.intValue) } ?? FileMetadata.defaultMode
                output.writeTreeEntry(folder, relativePath, try DataObjectStore.shared.store(fileAt: itemURL), mode)
            }
        }

        return .init(exitCode: exitCode, resolvedSandboxPath: canonicalSandboxPath,
                     missingOutputFiles: missingOutputFiles, missingOutputFolders: missingOutputFolders)
    }
}

/// A tool run that never reached the tool. These reach the node's output ports as text, so
/// each case says what happened in a sentence rather than in the enum's debug form.
public enum LocalFileSystemToolError: Error, CustomStringConvertible {
    case toolNotFound(path: String)
    case toolNotExecutable(path: String)
    case failedToWriteInputFile(fileName: String, underlying: Error)
    case failedToReadOutputFile(fileName: String)
    case processLaunchFailed(underlying: Error)

    public var description: String {
        switch self {
        case .toolNotFound(let path):
            return "no tool exists at '\(path)'"
        case .toolNotExecutable(let path):
            return "the file at '\(path)' is not executable"
        case .failedToWriteInputFile(let fileName, let underlying):
            return "'\(fileName)' could not be written into the sandbox: \(underlying)"
        case .failedToReadOutputFile(let fileName):
            return "the tool produced no '\(fileName)'"
        case .processLaunchFailed(let underlying):
            return "the tool could not be launched: \(underlying)"
        }
    }
}

/// The temporary sandbox could not be created.
///
/// Its own type rather than a case of `LocalFileSystemToolError`, because conformance to
/// `UnrecoverableError` is per type and the other cases are ordinary node failures — a tool
/// that is missing, a tool that produced no output. Another node using another tool can still
/// build after those. Not after this one: every tool runs inside a sandbox, so if one cannot
/// be created there is nowhere left to work and the next node hits the same wall.
///
/// Stopping is right even once tool execution moves out to a separate runner process, on
/// another machine or in a container. There the runner dies and recovery becomes the server's
/// job — switch to another runner, or wait for this one to cycle and reconnect — which is a
/// decision that belongs a level up, not inside the thing that has run out of room.
public struct SandboxCreationError: UnrecoverableError {
    public let underlying: Error

    public init(underlying: Error) {
        self.underlying = underlying
    }

    public var unrecoverableDescription: String {
        """
        Could not create a temporary directory to run tools in.

        \(underlying.localizedDescription)

        Every tool runs inside one, so nothing can be built until this is fixed. Check free
        space and permissions on the volume holding TMPDIR.
        """
    }
}
