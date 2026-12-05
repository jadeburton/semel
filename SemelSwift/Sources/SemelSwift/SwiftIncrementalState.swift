//
//  SwiftIncrementalState.swift
//  SemelSwift
//
//  What an incremental Swift compile carries from one run to the next (B-172), as one tree
//  in the graph: the driver's dependency records, the objects they describe, how many runs
//  from a state have made it, and the fingerprint of everything but the sources it was made
//  under. The engine hands it back as the node's `previousState`; nothing is kept in a
//  folder of the machine's, and a state is a value in the object store, which no run can
//  change: a compile that crashes, fails or writes nonsense leaves the state it was handed
//  as it was.
//
//  Guards against a compiler's bug carried from run to run:
//  - The state is used only when its fingerprint is this run's: the same configuration,
//    tool and SDK, and the same bytes of every header, framework and macro the compile
//    reads. The sources may differ, and the driver compares those by their content
//    (`-enable-incremental-file-hashing`). So may an imported Swift module: the compiler
//    writes into a module what each of its declarations is, and the driver recompiles only
//    the files that use one that changed. The driver takes a module as changed when it is
//    newer than its last run, so a module that is not the one the state was made with is
//    laid with the time of this run (`importedModulesDiffering`), whatever its object's.
//  - After `incrementalCleanEvery` runs from a state, the next is clean.
//  - A run that used a state is not `reproducible`: what it wrote is never cached, so an
//    object it kept wrongly reaches no other build and no other machine.
//  - A run from a state that fails for anything but a diagnostic in a source runs again
//    clean (`SwiftCompiler`).

import CryptoKit
import Foundation
import SemelNodeKit

struct SwiftIncrementalState {
    static let fingerprintFile = "fingerprint"
    static let runsFile = "runs"
    /// What the fingerprint was taken over, a line per file, kept to say what differed when a
    /// state is not used.
    static let inputsFile = "inputs"
    /// The driver's records, `<source>.swiftdeps` each and the module's own.
    static let recordsFolder = "incremental"
    /// Among the records, the module's own outputs — the `.swiftmodule`, the Objective-C
    /// interface — by their names after this, laid where the compile writes them.
    static let moduleOutputsPrefix = "module-outputs/"

    let fingerprint: String
    let inputs: String
    /// Runs from a state that led here; 0 for a state a clean run made.
    let runs: Int
    /// Each object, by its path under `objects/`.
    let objects: [String: String]
    /// Each record, by its path under `incremental/`.
    let records: [String: String]

    init(inputs: String, runs: Int, objects: [String: String], records: [String: String]) {
        self.fingerprint = Self.fingerprint(ofInputs: inputs)
        self.inputs = inputs
        self.runs = runs
        self.objects = objects
        self.records = records
    }

    /// The state a value holds; nil for none — a node that has not run, a value that is no
    /// tree of this form.
    init?(value: NodeValue?) {
        guard case .value(let hash)? = value,
              let json = try? hash.resolveAsString(),
              let tree = try? TypeRegistry.decodeAndCast(encodedJSON: json) as TreeManifest else {
            return nil
        }
        var files: [String: String] = [:]
        for entry in tree.entries {
            if case .file(let fileHash, _) = entry.content {
                files[entry.path] = fileHash
            }
        }
        guard let inputsHash = files[Self.inputsFile], let runsHash = files[Self.runsFile],
              let inputs = try? inputsHash.resolveAsString(),
              let runs = Int((try? runsHash.resolveAsString()) ?? "") else {
            return nil
        }
        let objectsPrefix = "\(SwiftCompiler.objectsFolder)/"
        let recordsPrefix = "\(Self.recordsFolder)/"
        self.init(inputs: inputs, runs: runs,
                  objects: files.filter { $0.key.hasPrefix(objectsPrefix) }
                                .reduce(into: [:]) { $0[String($1.key.dropFirst(objectsPrefix.count))] = $1.value },
                  records: files.filter { $0.key.hasPrefix(recordsPrefix) }
                                .reduce(into: [:]) { $0[String($1.key.dropFirst(recordsPrefix.count))] = $1.value })
    }

    /// The state as the tree the node publishes.
    func value() throws -> NodeValue {
        var entries = [TreeManifestEntry(path: Self.fingerprintFile, hash: try fingerprint.intern(), mode: FileMetadata.defaultMode),
                       TreeManifestEntry(path: Self.inputsFile, hash: try inputs.intern(), mode: FileMetadata.defaultMode),
                       TreeManifestEntry(path: Self.runsFile, hash: try String(runs).intern(), mode: FileMetadata.defaultMode)]
        for (path, hash) in objects.sorted(by: { $0.key < $1.key }) {
            entries.append(TreeManifestEntry(path: "\(SwiftCompiler.objectsFolder)/\(path)", hash: hash, mode: FileMetadata.defaultMode))
        }
        for (path, hash) in records.sorted(by: { $0.key < $1.key }) {
            entries.append(TreeManifestEntry(path: "\(Self.recordsFolder)/\(path)", hash: hash, mode: FileMetadata.defaultMode))
        }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    /// The fingerprint of everything a compile reads but its sources: the configuration's
    /// text — the tool, the SDK, every flag — and each other file by its path and its bytes.
    static func inputs(configuration: String, files: [FileNameAndContent]) -> String {
        var text = configuration + "\n"
        for file in files.sorted(by: { $0.filePath < $1.filePath }) {
            text += "\(file.filePath)\t\(file.hash)\t\(file.symbolicLinkTarget ?? "")\n"
        }
        return text
    }

    /// What a state is used under: every line of `inputs`, an imported module's by its path.
    static func fingerprint(ofInputs inputs: String) -> String {
        SHA256.hash(data: Data(withoutImportedModuleContent(inputs).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The lines of `inputs` that are not this state's, a few, for a run to say why it did
    /// not start from the state.
    func linesDiffering(from inputs: String) -> [String] {
        let mine = Set(self.inputs.split(separator: "\n"))
        return inputs.split(separator: "\n").filter { !mine.contains($0) }.prefix(8).map(String.init)
    }

    /// Whether the input at `path` is an imported Swift module, which the driver follows
    /// from run to run itself: `modules/GRDB.swiftmodule`.
    static func isImportedSwiftModule(_ path: Substring) -> Bool {
        path.hasSuffix(".swiftmodule")
    }

    /// The paths of the imported Swift modules in `inputs` that are not the ones this state
    /// was made with, in path order: the ones the driver has to see as changed.
    func importedModulesDiffering(from inputs: String) -> [String] {
        let mine = Set(self.inputs.split(separator: "\n"))
        return inputs.split(separator: "\n")
            .filter { line in !mine.contains(line) && Self.isImportedSwiftModule(Self.path(ofLine: line)) }
            .map { String(Self.path(ofLine: $0)) }
    }

    /// The path a line of `inputs` names, or the whole line for one of the configuration's.
    private static func path(ofLine line: Substring) -> Substring {
        line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).first ?? line
    }

    /// `inputs` as the fingerprint is taken of it: an imported Swift module by its path
    /// alone, as its bytes are the driver's to compare.
    private static func withoutImportedModuleContent(_ inputs: String) -> String {
        inputs.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3, isImportedSwiftModule(fields[0]) else {
                return String(line)
            }
            return "\(fields[0])\t\t\(fields[2])"
        }.joined(separator: "\n")
    }

    /// One line saying what the driver compiled, from its `-driver-show-incremental`
    /// remarks: `Incremental: compiled 1 of 170 files from the state.` Each file the driver
    /// queued is named in a remark `{compile: <object> <= <source>}`, once or more.
    ///
    /// A driver handed records it will not use — a source they name is gone, the arguments
    /// are not the ones they were made with — says so in a remark of its own and compiles
    /// every file, queuing none by name, so a count of the queued remarks would be 0.
    static func summary(driverRemarks: String, sources: Int, fromState: Bool) -> String {
        let remarks = driverRemarks.split(separator: "\n")
        var compiled = Set<String>()
        for line in remarks where line.contains("Incremental compilation: Queuing") {
            if let start = line.range(of: "<= "), let end = line.range(of: "}", range: start.upperBound..<line.endIndex) {
                compiled.insert(String(line[start.upperBound..<end.lowerBound]))
            }
        }
        let recordsSetAside = remarks.filter { line in
            recordsSetAsideRemarks.contains { line.contains("Incremental compilation: \($0)") }
        }
        let count = fromState && recordsSetAside.isEmpty ? compiled.count : sources
        var summary = "Incremental: compiled \(count) of \(sources) files " + (fromState ? "from the state.\n" : "clean.\n")
        if fromState, !recordsSetAside.isEmpty {
            summary += recordsSetAside.prefix(5).map { "  \($0.trimmingCharacters(in: .whitespaces))\n" }.joined()
            return summary
        }
        // Every file from a state: the driver says why, in a remark that is none of the
        // per-file ones.
        if fromState, count == sources {
            let perFile = ["Queuing", "Skipping", "May skip", "Reading dependencies", "Scheduling", "not scheduling"]
            let reasons = driverRemarks.split(separator: "\n")
                .filter { line in line.contains("Incremental compilation:") && !perFile.contains { line.contains($0) } }
                .prefix(5)
            summary += reasons.map { "  \($0.trimmingCharacters(in: .whitespaces))\n" }.joined()
        }
        return summary
    }

    /// How swift-driver begins a remark saying it set its records aside and compiles the
    /// module clean: "Incremental compilation has been disabled, because …" (or ": …"), and
    /// "Disabling incremental build: …".
    private static let recordsSetAsideRemarks = ["Incremental compilation has been disabled", "Disabling incremental build"]

    /// Whether a failed compile's error stream holds a diagnostic in a source — `path.swift:
    /// 12:5: error:` — which a clean compile would only repeat. Anything else, from a run
    /// that used a state, may be the state's doing.
    static func failedOnASource(errorOutput: String) -> Bool {
        errorOutput.range(of: #"\.swift:[0-9]+:[0-9]+: error:"#, options: .regularExpression) != nil
    }
}
