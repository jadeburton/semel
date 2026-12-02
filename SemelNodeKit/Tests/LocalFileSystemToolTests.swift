//
//  LocalFileSystemToolTests.swift
//  SemelNodeKit
//

@testable import SemelNodeKit
import Foundation
import XCTest

/// B-02. Hermeticity is load-bearing: a tool's output must be a function of its declared
/// inputs, so what the user's shell happens to export, and where the Semel process happens
/// to be running, must be invisible to it. These pin the two properties the sandboxed
/// runner already has, so a change that starts inheriting either fails here and not in a
/// cache that hits on one machine and misses on the next.
final class LocalFileSystemToolTests: XCTestCase {

    private var userStore: DataObjectStore!

    /// A store of this test's own: the runner stores every output it collects (B-116),
    /// and the user's store is not the place for a test's bytes.
    override func setUp() {
        super.setUp()
        userStore = DataObjectStore.shared
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-tool-tests/\(UUID().uuidString)", isDirectory: true)
        DataObjectStore.shared = DataObjectStore(storeRoot: root)
    }

    override func tearDown() {
        DataObjectStore.shared = userStore
        super.tearDown()
    }

    private func runShell(_ script: String) throws -> SimplifiedToolExecuteResult {
        try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", script],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: [])
    }

    func test_aToolDoesNotSeeTheParentProcessEnvironment() throws {
        setenv("SEMEL_TEST_LEAK", "leaked", 1)
        defer { unsetenv("SEMEL_TEST_LEAK") }

        let result = try runShell("echo \"marker=[$SEMEL_TEST_LEAK]\"")

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        XCTAssertTrue(result.infoOutput.contains("marker=[]"),
                      "the parent's environment must not reach the tool, got: \(result.infoOutput)")
    }

    /// The variables a tool does get are the sandbox's, not the user's: HOME and TMPDIR
    /// both point inside the sandbox, so a tool that writes "somewhere in $HOME" still
    /// cannot escape it. PATH is fixed rather than inherited.
    func test_theEnvironmentAToolGetsIsTheSandboxes() throws {
        // `pwd -P` resolves /var to /private/var, which is how resolvedSandboxPath is reported.
        let result = try runShell("""
            echo "home=$(cd "$HOME" && pwd -P)"; echo "tmp=$(cd "$TMPDIR" && pwd -P)"; echo "path=$PATH"
            """)

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        XCTAssertTrue(result.infoOutput.contains("home=\(result.resolvedSandboxPath)\n"),
                      "HOME must be the sandbox, got: \(result.infoOutput)")
        XCTAssertTrue(result.infoOutput.contains("tmp=\(result.resolvedSandboxPath)\n"),
                      "TMPDIR must be the sandbox, got: \(result.infoOutput)")
        XCTAssertTrue(result.infoOutput.contains("path=/usr/bin:/bin:/usr/sbin:/sbin"),
                      "PATH must be fixed, not inherited, got: \(result.infoOutput)")
    }

    /// Declared environment — what a node's configuration passes — does reach the tool.
    /// It is an input, in the cache key like any other.
    func test_aDeclaredVariableReachesTheTool() throws {
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "echo \"declared=[$SEMEL_DECLARED]\""],
                     environment: ["SEMEL_DECLARED": "yes"],
                     inputFiles: [],
                     expectedOutputFileNames: [])

        XCTAssertTrue(result.infoOutput.contains("declared=[yes]"), "got: \(result.infoOutput)")
    }

    /// An argument names the sandbox through a stable alias, a link the node names, which
    /// leads to the folder the tool runs in for the run and is gone after it (B-172).
    func test_anArgumentNamesTheSandboxThroughAStableAlias() throws {
        let name = "test-alias-\(UUID().uuidString)"
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "echo \"alias=[$0]\"; cd \"$0\" && echo \"leads=[$(pwd -P)]\"; echo \"key=[$\(ToolSandbox.stableAliasNameKey)]\"",
                                 ToolSandbox.stableAliasToken],
                     environment: [ToolSandbox.stableAliasNameKey: name],
                     inputFiles: [],
                     expectedOutputFileNames: [])

        let link = ToolSandbox.stableAliasFolder.appendingPathComponent(name).path
        XCTAssertTrue(result.infoOutput.contains("alias=[\(link)]"), "got: \(result.infoOutput)")
        XCTAssertTrue(result.infoOutput.contains("leads=[\(result.resolvedSandboxPath)]"), "got: \(result.infoOutput)")
        XCTAssertTrue(result.infoOutput.contains("key=[]"), "the name is the runner's, not the tool's: \(result.infoOutput)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: link), "the alias goes with the run")
    }

    /// A declared value names the sandbox by its token, which the tool sees as the folder it
    /// runs in: what a node tells rustc to remap to `/semel` (B-172).
    func test_aDeclaredValueNamesTheSandboxByItsToken() throws {
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "echo \"remap=[$SEMEL_REMAP]\""],
                     environment: ["SEMEL_REMAP": "--remap-path-prefix=\(ToolSandbox.realRootToken)=/semel"],
                     inputFiles: [],
                     expectedOutputFileNames: [])

        XCTAssertTrue(result.infoOutput.contains("remap=[--remap-path-prefix=\(result.resolvedSandboxPath)=/semel]"),
                      "got: \(result.infoOutput)")
    }

    /// B-157. A shim in `/usr/bin` a tool runs — flex's `m4`, the `xcrun` SwiftPM asks for
    /// an SDK — resolves through `DEVELOPER_DIR` before `xcode-select`, so a tool is given
    /// the developer folder its toolchain was discovered in and reaches that Xcode's tools.
    func test_aToolIsGivenTheDeveloperFolderTheMachineNames() throws {
        let developerDirectory = try XCTUnwrap(MachineQuery.output(of: "/usr/bin/xcode-select", ["-p"]),
                                               "this machine names no developer folder")

        let result = try runShell("echo \"developer=[$DEVELOPER_DIR]\"")

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        XCTAssertTrue(result.infoOutput.contains("developer=[\(developerDirectory)]"), "got: \(result.infoOutput)")
    }

    /// The folder a runner is made with is the one the tool sees, whatever the process
    /// running it was started with; a runner made with none gives the tool none.
    func test_theDeveloperFolderARunnerIsGivenReachesTheTool() throws {
        let script = ["-c", "echo \"developer=[${DEVELOPER_DIR-unset}]\""]

        let given = try LocalFileSystemTool(localPath: "/bin/sh", developerDirectory: "/Applications/Other.app/Contents/Developer")
            .execute(arguments: script, environment: [:], inputFiles: [], expectedOutputFileNames: [])
        let none = try LocalFileSystemTool(localPath: "/bin/sh", developerDirectory: nil)
            .execute(arguments: script, environment: [:], inputFiles: [], expectedOutputFileNames: [])

        XCTAssertTrue(given.infoOutput.contains("developer=[/Applications/Other.app/Contents/Developer]"), "got: \(given.infoOutput)")
        XCTAssertTrue(none.infoOutput.contains("developer=[unset]"), "got: \(none.infoOutput)")
    }

    func test_aToolRunsInsideItsSandboxNotTheProcessWorkingDirectory() throws {
        let result = try runShell("pwd -P")

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        let cwd = result.infoOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(cwd, result.resolvedSandboxPath,
                       "the working directory must be the per-run sandbox")
        XCTAssertNotEqual(cwd, FileManager.default.currentDirectoryPath,
                          "the tool must not inherit where Semel itself is running")
    }

    // MARK: - Output folders (B-63)

    /// A tool that decides its own file set writes a folder; every file under it, at any
    /// depth, comes back with its path below the folder and its mode, so an executable
    /// inside a tree stays one. The order is the sorted path order, whatever the file
    /// system's, so the tree a node builds from them is one value.
    func test_everyFileOfAnExpectedOutputFolderComesBackWithPathAndMode() throws {
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", """
                mkdir -p out/en.lproj out/zz && printf car > out/Assets.car && \
                printf strings > out/en.lproj/Localizable.strings && printf run > out/zz/tool && chmod 755 out/zz/tool
                """],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: [],
                     expectedOutputFolders: ["out"])

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        let files = try XCTUnwrap(result.outputTrees["out"])
        XCTAssertEqual(files.map(\.path), ["Assets.car", "en.lproj/Localizable.strings", "zz/tool"])
        XCTAssertEqual(try files.map { try XCTUnwrap($0.hash).resolveAsString() }, ["car", "strings", "run"])
        XCTAssertEqual(files.map(\.mode), [0o644, 0o644, 0o755])
    }

    /// B-116. An output file reaches the caller as a stored object: the hash resolves to
    /// what the tool wrote, and the sandbox it was written in is gone.
    func test_anExpectedOutputFileComesBackStored() throws {
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "printf 'object bytes that are longer than a digest' > out.o"],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: ["out.o"])

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        let hash = try XCTUnwrap(result.outputFiles["out.o"])
        XCTAssertEqual(try hash.resolveAsString(), "object bytes that are longer than a digest")
        XCTAssertTrue(DataObjectStore.shared.exists(hash: hash))
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.resolvedSandboxPath))
    }

    /// `actool --compile <dir>` writes into a directory it does not create, so an expected
    /// output folder is there before the tool runs; one the tool leaves empty is an empty
    /// tree, which is a value.
    func test_anExpectedOutputFolderExistsWhenTheToolRunsAndMayStayEmpty() throws {
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "test -d out && test -d nested/deeper"],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: [],
                     expectedOutputFolders: ["out", "nested/deeper"])

        XCTAssertEqual(result.exitCode, 0, "the folders must exist before the tool runs: \(result.errorOutput)")
        XCTAssertEqual(result.outputTrees["out"]?.count ?? 0, 0)
        XCTAssertTrue(result.errorOutput.isEmpty, result.errorOutput)
    }

    /// A tool that fails has said why in its own output; the file it then did not write is
    /// a fact on the result and not a line under that output, so a compile error reads as
    /// the compiler wrote it. A tool that exits cleanly without its output leaves the same
    /// fact, which is the one case a node publishes as a condition of its own.
    func test_anOutputTheToolDidNotWriteIsAFactNotALineInItsLog() throws {
        let failed = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "echo 'bad.c:1:1: error: unknown type' >&2; exit 1"],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: ["out.o"])

        XCTAssertEqual(failed.exitCode, 1)
        XCTAssertEqual(failed.errorOutput.trimmingCharacters(in: .whitespacesAndNewlines), "bad.c:1:1: error: unknown type")
        XCTAssertEqual(failed.missingOutputFiles, ["out.o"])
        XCTAssertEqual(try failed.asOutputNodeValue(tool: "clang", subject: nil).errorDocument()?.diagnostic,
                       .tool(text: "bad.c:1:1: error: unknown type", tool: "clang"))

        let silent = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "true"],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: ["out.o"])

        XCTAssertEqual(silent.exitCode, 0)
        XCTAssertTrue(silent.errorOutput.isEmpty, silent.errorOutput)
        XCTAssertEqual(silent.missingOutputFiles, ["out.o"])
        XCTAssertEqual(try silent.asOutputNodeValue(tool: "clang", subject: nil).errorDocument()?.diagnostic,
                       .engine(.toolWroteNothing(tool: "clang", status: 0, paths: ["out.o"])))
    }

    /// A file laid as new has the time it is laid at, where another keeps its stored
    /// object's, which here is a year 2001's; the object keeps its own.
    func test_aFileLaidAsNewHasTheTimeItIsLaidAt() throws {
        let hash = try "module".intern()
        let objectPath = DataObjectStore.shared.objectURL(hash: hash).path
        let longAgo = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: objectPath)
        let laid = FileNameAndContent(filePath: "new/A.swiftmodule", hash: hash)
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "stat -f %m old/A.swiftmodule new/A.swiftmodule"],
                     environment: [:],
                     inputFiles: [FileNameAndContent(filePath: "old/A.swiftmodule", hash: hash), laid.laidAsNew()],
                     expectedOutputFileNames: [])

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        let times = result.infoOutput.split(separator: "\n").compactMap { TimeInterval(String($0)) }
        XCTAssertEqual(times.count, 2, result.infoOutput)
        XCTAssertEqual(times.first, longAgo.timeIntervalSince1970)
        XCTAssertGreaterThan(times.last ?? 0, Date().timeIntervalSince1970 - 60)
        let objectTime = try FileManager.default.attributesOfItem(atPath: objectPath)[.modificationDate] as? Date
        XCTAssertEqual(objectTime, longAgo)
    }

    /// A confined tool writes in its sandbox and nowhere else, and reaches no network; the
    /// key that asked for it is not in its environment.
    func test_aConfinedToolWritesOnlyInItsSandboxAndReachesNoNetwork() throws {
        let result = try runReachingOut(environment: [ToolSandbox.confinementKey: "true"])

        XCTAssertEqual(result.output.infoOutput, "wrote inside\nnetwork 7\n0\n\n", result.output.errorOutput)
        XCTAssertNotNil(result.output.outputFiles["inside.txt"])
        XCTAssertFalse(result.wroteOutside)
    }

    /// The same tool unconfined writes where it likes and reaches a listener, which is what
    /// the test above relies on telling apart: curl's 52 is an empty reply from the
    /// listener, 7 a connection it could not make.
    func test_anUnconfinedToolWritesOutsideItsSandboxAndReachesTheNetwork() throws {
        let result = try runReachingOut(environment: [:])

        XCTAssertEqual(result.output.infoOutput, "wrote inside\nwrote outside\nnetwork 52\n0\n\n", result.output.errorOutput)
        XCTAssertTrue(result.wroteOutside)
    }

    /// A confined tool may make a scratch file in the user's temporary folder, where a
    /// confined process's Foundation puts its temporary files whatever `TMPDIR` says.
    func test_aConfinedToolWritesInTheUsersTemporaryFolder() throws {
        let scratch = "\(ToolSandbox.userWritableFolders.temporary)/semel-confined-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", "echo scratch > '\(scratch)' && echo wrote scratch"],
                     environment: [ToolSandbox.confinementKey: "true"],
                     inputFiles: [],
                     expectedOutputFileNames: [])

        XCTAssertEqual(result.infoOutput, "wrote scratch\n\n", result.errorOutput)
        XCTAssertTrue(ToolSandbox.userWritableFolders.temporary.hasPrefix("/private/"), ToolSandbox.userWritableFolders.temporary)
    }

    /// A confined tool keeps the `DYLD_*` variables it is given, which `sandbox-exec` would
    /// strip: a test run is inserted with a library through one. The tool is compiled here,
    /// because every program the system ships is protected and is stripped of them anyway.
    func test_aConfinedToolKeepsTheDyldVariables() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-dyld-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("printer.c")
        let printer = folder.appendingPathComponent("printer")
        let program = """
            #include <stdio.h>
            #include <stdlib.h>
            int main(void) {
                const char *value = getenv("DYLD_FALLBACK_LIBRARY_PATH");
                puts(value ? value : "none");
                return 0;
            }

            """
        try Data(program.utf8).write(to: source)
        let compiler = try LocalFileSystemTool(localPath: "/usr/bin/cc")
            .execute(arguments: ["-o", printer.path, source.path], environment: [:], inputFiles: [], expectedOutputFileNames: [])
        XCTAssertEqual(compiler.exitCode, 0, compiler.errorOutput)

        let result = try LocalFileSystemTool(localPath: printer.path)
            .execute(arguments: [],
                     environment: [ToolSandbox.confinementKey: "true", "DYLD_FALLBACK_LIBRARY_PATH": "/semel-kept"],
                     inputFiles: [],
                     expectedOutputFileNames: [])

        XCTAssertEqual(result.infoOutput, "/semel-kept\n\n", result.errorOutput)
    }

    /// Without the launcher beside Semel's executables a confined tool does not run at all,
    /// and the error says where it was looked for.
    func test_withoutTheLauncherAConfinedToolDoesNotRun() throws {
        let searchFolders = ShippedBinary.searchFolders
        defer { ShippedBinary.searchFolders = searchFolders }
        ShippedBinary.searchFolders = [URL(fileURLWithPath: "/semel-nowhere")]

        let tool = try LocalFileSystemTool(localPath: "/bin/sh")
        XCTAssertThrowsError(try tool.execute(arguments: ["-c", "true"], environment: [ToolSandbox.confinementKey: "true"],
                                              inputFiles: [], expectedOutputFileNames: [])) { error in
            XCTAssertTrue("\(error)".contains("semel-confine"), "\(error)")
            XCTAssertTrue("\(error)".contains("/semel-nowhere"), "\(error)")
        }
    }

    /// A tool that writes in its sandbox and outside it, and connects to a listener this
    /// test starts on the loopback. Outside is `/private/tmp`, not the user's temporary
    /// folder, which a confined tool may write in.
    private func runReachingOut(environment: [String: String]) throws -> (output: SimplifiedToolExecuteResult, wroteOutside: Bool) {
        let outside = "/private/tmp/semel-reaching-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: outside) }
        let port = Int.random(in: 20_000...40_000)
        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        listener.arguments = ["-l", "127.0.0.1", String(port)]
        listener.standardOutput = FileHandle.nullDevice
        try listener.run()
        defer { listener.terminate() }
        Thread.sleep(forTimeInterval: 0.5)
        let script = """
            echo inside > inside.txt && echo wrote inside
            echo outside > '\(outside)' 2>/dev/null && echo wrote outside
            /usr/bin/curl -s -m 5 http://127.0.0.1:\(port) >/dev/null 2>&1; echo "network $?"
            env | grep -c SEMEL_CONFINED
            """
        let output = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", script],
                     environment: environment,
                     inputFiles: [],
                     expectedOutputFileNames: ["inside.txt"])
        return (output, FileManager.default.fileExists(atPath: outside))
    }

    /// A stream that is not UTF-8 throughout — two frontends' writes interleaved inside a
    /// character, say — is still read, the bytes that are not replaced, rather than lost.
    func test_aStreamWithABrokenCharacterIsStillRead() throws {
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", #"printf 'before\n\342\200 broken\nafter: \342\200\230quoted\342\200\231\n' >&2; printf 'out \342\n'"#],
                     environment: [:],
                     inputFiles: [],
                     expectedOutputFileNames: [])

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.errorOutput.hasPrefix("before\n"), result.errorOutput)
        XCTAssertTrue(result.errorOutput.contains("after: \u{2018}quoted\u{2019}\n"), result.errorOutput)
        XCTAssertTrue(result.infoOutput.hasPrefix("out "), result.infoOutput)
    }

    /// A link among the inputs is laid as the link it is, beside the files it names (B-77),
    /// and a file given a mode is laid with it, writable, where the store's objects are
    /// read-only; in an output folder a link comes back as the link it is, and what it names
    /// is reported once, where it is — not again through the link.
    func test_aLinkIsLaidAsALinkAndComesBackAsOneFromTheOutputFolder() throws {
        let file = FileNameAndContent(filePath: "out/Tiny.framework/Versions/A/Tiny", hash: try "binary".intern(), mode: 0o755)
        let result = try LocalFileSystemTool(localPath: "/bin/sh")
            .execute(arguments: ["-c", """
                test -L out/Tiny.framework/Versions/Current && test -L out/Tiny.framework/Tiny && \
                test -w out/Tiny.framework/Versions/A/Tiny && test -x out/Tiny.framework/Versions/A/Tiny && \
                readlink out/Tiny.framework/Versions/Current && cat out/Tiny.framework/Tiny
                """],
                     environment: [:],
                     inputFiles: [file,
                                  FileNameAndContent(symbolicLinkAt: "out/Tiny.framework/Versions/Current", target: "A"),
                                  FileNameAndContent(symbolicLinkAt: "out/Tiny.framework/Tiny", target: "Versions/Current/Tiny")],
                     expectedOutputFileNames: [],
                     expectedOutputFolders: ["out"])

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        XCTAssertEqual(result.infoOutput, "A\nbinary\n")
        XCTAssertEqual(result.outputTrees["out"], [
            TreeManifestEntry(path: "Tiny.framework/Tiny", symbolicLinkTarget: "Versions/Current/Tiny"),
            TreeManifestEntry(path: "Tiny.framework/Versions/A/Tiny", hash: try "binary".intern(), mode: 0o755),
            TreeManifestEntry(path: "Tiny.framework/Versions/Current", symbolicLinkTarget: "A"),
        ])
    }

    /// The sandbox is gone when the tool is: nothing a tool leaves behind can be read by
    /// the next run.
    func test_theSandboxIsRemovedAfterTheRun() throws {
        let result = try runShell("echo leftover > leftover.txt")

        XCTAssertEqual(result.exitCode, 0, result.errorOutput)
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.resolvedSandboxPath),
                       "the sandbox must be deleted once the tool has run")
    }

    /// Phase 1 runs every ready node concurrently, so tools launch from many threads at
    /// once. A pipe's write end that stays open in the parent — Foundation does not close
    /// it reliably under concurrent launches — or that a sibling child inherits before its
    /// own spawn keeps the reader waiting for an EOF that never comes: the first IceCubes
    /// build with 86 ready nodes hung with every tool exited and every thread in
    /// `readDataToEndOfFile`. The runner closes its own write ends and marks the pipes
    /// close-on-exec, and this pins it: two dozen concurrent runs all come back.
    func test_manyConcurrentRunsAllComeBack() throws {
        let expectation = expectation(description: "every concurrent tool run returns")
        expectation.expectedFulfillmentCount = 24

        var failures: [String] = []
        let lock = NSLock()

        for index in 0..<24 {
            DispatchQueue.global().async {
                do {
                    // Staggered durations and more than a pipe buffer of output on both
                    // streams, so launches overlap the way real compiles do.
                    let result = try self.runShell("""
                        sleep 0.\(index % 5); head -c 100000 /dev/zero | tr '\\0' x; echo run\(index); \
                        head -c 100000 /dev/zero | tr '\\0' y 1>&2; echo err\(index) 1>&2
                        """)
                    if result.exitCode != 0 || !result.infoOutput.contains("run\(index)") || !result.errorOutput.contains("err\(index)") {
                        lock.lock(); failures.append("run \(index): \(result.exitCode) \(result.infoOutput) \(result.errorOutput)"); lock.unlock()
                    }
                } catch {
                    lock.lock(); failures.append("run \(index): \(error)"); lock.unlock()
                }
                expectation.fulfill()
            }
        }

        wait(for: [expectation], timeout: 30)
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }
}

extension NodeValue {
    /// The document an error value names, read back; nil for a value or another reason.
    func errorDocument() throws -> ErrorDocument? {
        guard case .noValue(.error(let hash)) = self else {
            return nil
        }
        try TypeRegistry.register(types: [ErrorDocument.self])
        return ErrorDocument.read(documentHash: hash)
    }
}
