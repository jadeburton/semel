//
//  PathArgumentTests.swift
//  SemelCLITests
//
//  How every command reads the paths it is given, scenario by scenario, against a real
//  engine in this process: where a pushed file lands in the input tree, what a removal
//  took, where a copy was written. Two kinds of path, and the rules for each:
//
//  - A path on disk — `push`'s sources, `watch`'s folder — names a place under the base.
//    Relative, it is read from the session's current directory there; absolute or from
//    `~`, it is that place, written as it is or with symlinks resolved. A place outside the
//    base, `..` past its root included, is refused, never read as some place inside it.
//  - A path in the engine's tree — `rm`, `cp`'s source, `ls`, `cd` — is read from the
//    current directory, a leading `/` its root, `.` and `..` folded as a shell folds them.
//

@testable import SemelCLI
@testable import SemelCore
import SemelNodeKit
import SemelProtocol
import SemelServer
import XCTest

final class PathArgumentTests: XCTestCase {

    private var connection: InProcessConnection!
    private var context: TestCommandContext!
    /// The base as `NSTemporaryDirectory()` gives it: under `/var`, which is a link to
    /// `/private/var`, so every test here also has a base whose path is not its real one.
    private var base: URL!
    /// What `base` resolves to.
    private var resolvedBase: String!
    private var outsideFiles: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared = DataObjectStore(storeRoot: Self.temporaryFolder())
        base = Self.temporaryFolder()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        resolvedBase = ExternalPathSanitizer.resolvedThroughExistingFolders(base.path)
        for path in ["top.c", "src/a.c", "src/deep/b.c", "lib/l.c", "my dir/a b.c"] {
            try write(path)
        }

        let database = try DatabaseLayer()
        let engine   = try BuildEngine(database: database, startProcessingLoop: false)
        BuildEngine.shared = engine
        let handler  = RequestHandler(engine: engine, database: database, databasePath: "/tmp/test-graph.sqlite",
                                      engineConfigurationFile: URL(fileURLWithPath: "/tmp/test-semel.engine.config"))
        connection   = InProcessConnection(handler: handler)
        context      = TestCommandContext(connection: connection, baseDirectory: base.path)
    }

    override func tearDownWithError() throws {
        BuildEngine.shared = nil
        connection = nil
        context = nil
        try? FileManager.default.removeItem(at: base)
        for file in outsideFiles {
            try? FileManager.default.removeItem(at: file)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private static func temporaryFolder() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-cli-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func write(_ relativePath: String, under folder: URL? = nil, contents: String = "int x;\n") throws {
        let url = (folder ?? base).appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    /// A file beside the base, named as one inside it is, so a path that left the base and
    /// were read as a path inside it would find the inside one.
    private func outsideTwin(of name: String) throws -> URL {
        let outside = base.deletingLastPathComponent().appendingPathComponent(name)
        try "outside\n".write(to: outside, atomically: true, encoding: .utf8)
        outsideFiles.append(outside)
        try write(name)
        return outside
    }

    private func run(_ verb: String, _ tokens: [String]) throws {
        switch verb {
        case "cd", "ls", "pwd": try NavigationPlugin().handle(verb: verb, tokens: tokens, context: context)
        default:                try FilePlugin().handle(verb: verb, tokens: tokens, context: context)
        }
    }

    /// Whether the input tree lists `path`, as `ls` asks: a removed file is marked, not
    /// gone, so the tree's node alone would still be there.
    private func held(_ path: String) -> Bool {
        let probe = TestCommandContext(connection: connection, baseDirectory: base.path)
        return !((try? probe.listEntries(Path(path), in: .input)) ?? []).isEmpty
    }

    private func assertHeld(_ paths: [String], file: StaticString = #filePath, line: UInt = #line) {
        for path in paths {
            XCTAssertTrue(held(path), "\(path) should be in the input tree; said: \(context.allOutput)", file: file, line: line)
        }
    }

    private func assertNothingPushed(file: StaticString = #filePath, line: UInt = #line) {
        for path in ["top.c", "src", "src/a.c", "lib", "my dir"] {
            XCTAssertFalse(held(path), "\(path) should not have been pushed; said: \(context.allOutput)", file: file, line: line)
        }
    }

    private func refusal(_ argument: String) -> String {
        "push: \(argument): only paths under \(base.path) can be pushed"
    }

    // MARK: - push: relative paths

    func test_push_aRelativePathIsReadFromTheRoot() throws {
        try run("push", ["src/a.c"])
        assertHeld(["src/a.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_push_aRelativePathIsReadFromTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src")
        try run("push", ["a.c", "deep/b.c"])
        assertHeld(["src/a.c", "src/deep/b.c"])
        XCTAssertFalse(held("a.c"))
    }

    func test_push_dotsAndDoubledSlashesAreFolded() throws {
        try run("push", ["./top.c", "src/./a.c", "lib//l.c", "src/deep/../a.c"])
        assertHeld(["top.c", "src/a.c", "lib/l.c"])
        XCTAssertFalse(held("src/deep/.."))
        XCTAssertEqual(context.errors, [])
    }

    func test_push_dotDotClimbsFromTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src/deep")
        try run("push", ["../a.c", "../../top.c", "../../lib"])
        assertHeld(["src/a.c", "top.c", "lib/l.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_push_dotPushesTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src")
        try run("push", ["."])
        assertHeld(["src/a.c", "src/deep/b.c"])
        XCTAssertFalse(held("top.c"))
    }

    /// `..` from the base's root names a place outside it: refused, not read as the file of
    /// that name inside the base.
    func test_push_dotDotPastTheRootIsRefusedNotFoldedIntoTheBase() throws {
        let name = "twin-\(UUID().uuidString).c"
        _ = try outsideTwin(of: name)

        try run("push", ["../\(name)"])

        XCTAssertFalse(held(name), "the file inside the base was pushed for one outside it")
        XCTAssertEqual(context.errors, [refusal("../\(name)")])
    }

    func test_push_dotDotPastTheRootFromAFolderIsRefused() throws {
        let name = "twin-\(UUID().uuidString).c"
        _ = try outsideTwin(of: name)
        context.currentDirectoryPath = Path("src")

        try run("push", ["../../\(name)"])

        XCTAssertFalse(held(name))
        XCTAssertEqual(context.errors, [refusal("../../\(name)")])
    }

    /// Climbing out and back in names a place inside the base, as a shell reads it.
    func test_push_dotDotOutAndBackInByTheBasesNameIsInside() throws {
        try run("push", ["../\(base.lastPathComponent)/top.c"])
        assertHeld(["top.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_push_aWildcardIsReadFromTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src")
        try run("push", ["*.c"])
        assertHeld(["src/a.c"])
        XCTAssertFalse(held("top.c"))
    }

    func test_push_namesWithSpaces() throws {
        try run("push", ["my dir/a b.c"])
        assertHeld(["my dir/a b.c"])
        XCTAssertEqual(context.errors, [])
    }

    // MARK: - push: absolute paths

    func test_push_anAbsolutePathUnderTheBaseIsPushed() throws {
        try run("push", [base.appendingPathComponent("src/a.c").path])
        assertHeld(["src/a.c"])
        XCTAssertEqual(context.errors, [])
    }

    /// From the root of the base, whatever the current directory.
    func test_push_anAbsolutePathIgnoresTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src")
        try run("push", [base.appendingPathComponent("top.c").path])
        assertHeld(["top.c"])
        XCTAssertFalse(held("src/top.c"))
    }

    /// `/private/var/…` for a base the session knows as `/var/…`, and the other way round.
    func test_push_anAbsolutePathWithSymlinksResolvedIsUnderTheBase() throws {
        XCTAssertNotEqual(resolvedBase, base.path, "the test needs a base whose path is a link")
        try run("push", [resolvedBase + "/src/a.c"])
        context.baseDirectory = resolvedBase
        try run("push", [base.appendingPathComponent("top.c").path])
        assertHeld(["src/a.c", "top.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_push_theBaseItselfPushesTheWholeTree() throws {
        try run("push", [base.path])
        assertHeld(["top.c", "src/a.c", "src/deep/b.c", "lib/l.c", "my dir/a b.c"])
    }

    func test_push_theBaseWithATrailingSlashPushesTheWholeTree() throws {
        try run("push", [base.path + "/"])
        assertHeld(["top.c", "src/deep/b.c"])
    }

    func test_push_anAbsoluteWildcardUnderTheBase() throws {
        try run("push", [base.path + "/src/*.c"])
        assertHeld(["src/a.c"])
        XCTAssertFalse(held("top.c"))
    }

    func test_push_anAbsolutePathWithDotDotThatStaysInside() throws {
        try run("push", [base.path + "/src/deep/../../top.c"])
        assertHeld(["top.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_push_anAbsolutePathWithDotDotThatLeavesIsRefused() throws {
        let name = "twin-\(UUID().uuidString).c"
        _ = try outsideTwin(of: name)
        let argument = base.path + "/src/../../\(name)"

        try run("push", [argument])

        XCTAssertFalse(held(name))
        XCTAssertEqual(context.errors, [refusal(argument)])
    }

    /// A folder beside the base whose name begins with the base's is not under it.
    func test_push_aSiblingWhoseNameBeginsWithTheBasesIsRefused() throws {
        let sibling = URL(fileURLWithPath: base.path + "-other")
        try write("a.c", under: sibling)
        outsideFiles.append(sibling)

        try run("push", [sibling.appendingPathComponent("a.c").path])

        XCTAssertEqual(context.errors, [refusal(sibling.appendingPathComponent("a.c").path)])
        XCTAssertFalse(held("a.c"))
    }

    func test_push_anAbsolutePathOutsideTheBaseIsRefused() throws {
        try run("push", ["/etc/hosts"])
        XCTAssertEqual(context.errors, [refusal("/etc/hosts")])
        assertNothingPushed()
    }

    /// `/src/a.c` is a path on disk, as every argument of `push` is, not the root of the
    /// tree as `ls` and `cd` read it: refused, naming the base, rather than pushing
    /// `src/a.c` from it.
    func test_push_aLeadingSlashIsTheDisksRootNotTheBases() throws {
        try run("push", ["/src/a.c"])
        XCTAssertEqual(context.errors, [refusal("/src/a.c")])
        assertNothingPushed()
    }

    func test_push_aHomePathOutsideTheBaseIsRefused() throws {
        let argument = "~/semel-no-such-\(UUID().uuidString).c"
        try run("push", [argument])
        XCTAssertEqual(context.errors, [refusal(argument)])
    }

    func test_push_anAbsolutePathWithSpaces() throws {
        try run("push", [base.path + "/my dir/a b.c"])
        assertHeld(["my dir/a b.c"])
    }

    /// One refusal does not stop the rest of the push.
    func test_push_aMixOfPathsPushesWhatItCanAndRefusesTheRest() throws {
        context.currentDirectoryPath = Path("src")
        try run("push", ["a.c", "/etc/hosts", base.path + "/top.c", "../lib/l.c", "nope.c"])

        assertHeld(["src/a.c", "top.c", "lib/l.c"])
        XCTAssertEqual(context.errors, [refusal("/etc/hosts"), "push: nope.c: no such file or directory"])
    }

    func test_push_anAbsolutePathToNothingUnderTheBaseIsNotFound() throws {
        let argument = base.path + "/src/nope.c"
        try run("push", [argument])
        XCTAssertEqual(context.errors, ["push: \(argument): no such file or directory"])
    }

    // MARK: - rm: paths in the tree

    /// What the server says it removed, file by file: a removed file is unpinned and left
    /// for the collector, so the tree alone does not show the removal.
    private func assertRemoved(_ files: [String], file: StaticString = #filePath, line: UInt = #line) {
        let removed = context.messages.compactMap { message in
            message.hasPrefix("Removed file: ") ? String(message.dropFirst("Removed file: ".count)) : nil
        }
        XCTAssertEqual(removed.sorted(), files.sorted(), "said: \(context.allOutput)", file: file, line: line)
    }

    private func pushEverything() throws {
        try run("push", ["."])
        // A fresh session on the same engine, so what follows is said alone.
        context = TestCommandContext(connection: connection, baseDirectory: base.path)
    }

    func test_rm_aRelativePathIsReadFromTheCurrentDirectory() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src")
        try run("rm", ["a.c"])
        assertRemoved(["src/a.c"])
        assertHeld(["top.c", "src/deep/b.c"])
    }

    func test_rm_dotDotClimbsFromTheCurrentDirectory() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src/deep")
        try run("rm", ["../a.c"])
        assertRemoved(["src/a.c"])
        assertHeld(["src/deep/b.c", "top.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_rm_dotSlashIsTheCurrentDirectory() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src")
        try run("rm", ["./a.c"])
        assertRemoved(["src/a.c"])
        XCTAssertEqual(context.errors, [])
    }

    /// A leading `/` is the tree's root, as `cp`, `ls` and `cd` read it.
    func test_rm_aLeadingSlashIsTheTreesRoot() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src")
        try run("rm", ["/top.c"])
        assertRemoved(["top.c"])
        assertHeld(["src/a.c"])
        XCTAssertEqual(context.errors, [])
    }

    func test_rm_aWildcardIsReadFromTheCurrentDirectory() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src")
        try run("rm", ["deep/*.c"])
        assertRemoved(["src/deep/b.c"])
        assertHeld(["src/a.c", "top.c"])
    }

    /// The root is never removed by naming it; `*` is how to remove what it holds.
    func test_rm_theRootIsRefused() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src")
        try run("rm", [".."])
        try run("rm", ["/"])
        XCTAssertEqual(context.errors.count, 2, "\(context.errors)")
        XCTAssertTrue(context.errors.allSatisfy { $0.contains("the root is not removed") }, "\(context.errors)")
        assertHeld(["top.c", "src/a.c", "lib/l.c"])
    }

    func test_rm_dotDotPastTheRootStaysAtTheRoot() throws {
        try pushEverything()
        try run("rm", ["../top.c"])
        assertRemoved(["top.c"])
    }

    func test_rm_namesWithSpaces() throws {
        try pushEverything()
        try run("rm", ["my dir/a b.c"])
        assertRemoved(["my dir/a b.c"])
        XCTAssertEqual(context.errors, [])
    }

    // MARK: - cp: a source in the tree, a destination on disk

    private func destination() throws -> URL {
        let folder = Self.temporaryFolder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        outsideFiles.append(folder)
        return folder
    }

    func test_cp_dotDotClimbsFromTheCurrentDirectory() throws {
        try pushEverything()
        let into = try destination()
        context.currentDirectoryPath = Path("src/deep")
        try run("cp", ["../a.c", into.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: into.appendingPathComponent("a.c").path), "\(context.allOutput)")
    }

    func test_cp_aLeadingSlashIsTheTreesRoot() throws {
        try pushEverything()
        let into = try destination()
        context.currentDirectoryPath = Path("src")
        try run("cp", ["/top.c", into.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: into.appendingPathComponent("top.c").path), "\(context.allOutput)")
    }

    func test_cp_intoAPathWithSpaces() throws {
        try pushEverything()
        let into = try destination().appendingPathComponent("with space")
        try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
        try run("cp", ["my dir/a b.c", into.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: into.appendingPathComponent("a b.c").path), "\(context.allOutput)")
    }

    // MARK: - cd and ls: paths in the tree

    func test_cd_climbsAndDescendsAsAShellDoes() throws {
        try pushEverything()
        try run("cd", ["src/deep"])
        XCTAssertEqual(context.currentDirectoryPath, Path("src/deep"))
        try run("cd", [".."])
        XCTAssertEqual(context.currentDirectoryPath, Path("src"))
        try run("cd", ["../lib"])
        XCTAssertEqual(context.currentDirectoryPath, Path("lib"))
        try run("cd", ["/src/deep"])
        XCTAssertEqual(context.currentDirectoryPath, Path("src/deep"))
        try run("cd", ["./"])
        XCTAssertEqual(context.currentDirectoryPath, Path("src/deep"))
        XCTAssertEqual(context.errors, [])
    }

    /// The tree's root has no parent: `..` there stays there, as `cd ..` does at `/`.
    func test_cd_dotDotAtTheRootStaysThere() throws {
        try pushEverything()
        try run("cd", [".."])
        XCTAssertEqual(context.currentDirectoryPath, .empty)
        try run("cd", ["src"])
        try run("cd", ["../../.."])
        XCTAssertEqual(context.currentDirectoryPath, .empty)
    }

    func test_ls_theRootByNameListsTheRoot() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src")
        try run("ls", ["/"])
        try run("ls", [".."])
        let listing = context.messages.joined(separator: "\n")
        XCTAssertEqual(listing.components(separatedBy: "top.c").count - 1, 2, listing)
        XCTAssertFalse(listing.contains("(empty)"), listing)
    }

    func test_ls_aLeadingSlashIsTheTreesRoot() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src/deep")
        try run("ls", ["/lib"])
        let listing = context.messages.joined(separator: "\n")
        XCTAssertTrue(listing.contains("l.c"), listing)
    }

    func test_ls_dotDotListsTheParent() throws {
        try pushEverything()
        context.currentDirectoryPath = Path("src/deep")
        try run("ls", [".."])
        let listing = context.messages.joined(separator: "\n")
        XCTAssertTrue(listing.contains("a.c"), listing)
        XCTAssertTrue(listing.contains("deep"), listing)
        XCTAssertFalse(listing.contains("top.c"), listing)
    }
}

// MARK: - watch: a folder on disk

/// `watch <folder>` reads its folder as `push` reads a source: a place on disk under the
/// base, passed to the watcher as its path from the base. The launch is recorded, not made.
final class WatchPathArgumentTests: XCTestCase {

    private var base: URL!
    private var context: TestCommandContext!
    private var launcher = RecordingWatcherLauncher()

    override func setUpWithError() throws {
        try super.setUpWithError()
        base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-cli-tests/\(UUID().uuidString)", isDirectory: true)
        for folder in ["src/app", "lib", "my dir"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try "x".write(to: base.appendingPathComponent("top.c"), atomically: true, encoding: .utf8)
        context = TestCommandContext(connection: RecordingConnection(), baseDirectory: base.path)
        launcher = RecordingWatcherLauncher()
        context.watcherLauncher = launcher
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
        try super.tearDownWithError()
    }

    private func watch(_ folder: String) throws {
        try EnginePlugin().handle(verb: "watch", tokens: [folder], context: context)
    }

    private var watchedFolder: String? { launcher.launches.last?[1] }

    func test_aRelativeFolderIsReadFromTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src")
        try watch("app")
        XCTAssertEqual(watchedFolder, "src/app")
    }

    func test_dotIsTheCurrentDirectoryAndAtTheRootTheWholeBase() throws {
        try watch(".")
        XCTAssertEqual(watchedFolder, ".")
        context.currentDirectoryPath = Path("src")
        try watch(".")
        XCTAssertEqual(watchedFolder, "src")
    }

    func test_dotDotClimbsFromTheCurrentDirectory() throws {
        context.currentDirectoryPath = Path("src/app")
        try watch("../../lib")
        XCTAssertEqual(watchedFolder, "lib")
    }

    func test_dotDotPastTheRootIsRefused() throws {
        try watch("..")
        XCTAssertEqual(context.errors, ["watch: ..: only folders under \(base.path) can be watched"])
        XCTAssertEqual(launcher.launches, [])
    }

    func test_anAbsoluteFolderUnderTheBaseIsWatched() throws {
        context.currentDirectoryPath = Path("lib")
        try watch(base.appendingPathComponent("src/app").path)
        XCTAssertEqual(watchedFolder, "src/app")
        XCTAssertEqual(context.errors, [])
    }

    func test_theBaseItselfIsTheWholeBase() throws {
        try watch(base.path)
        XCTAssertEqual(watchedFolder, ".")
        try watch(base.path + "/")
        XCTAssertEqual(watchedFolder, ".")
    }

    func test_anAbsoluteFolderWithSymlinksResolvedIsUnderTheBase() throws {
        let resolved = ExternalPathSanitizer.resolvedThroughExistingFolders(base.path)
        XCTAssertNotEqual(resolved, base.path, "the test needs a base whose path is a link")
        try watch(resolved + "/lib")
        XCTAssertEqual(watchedFolder, "lib")
    }

    func test_anAbsoluteFolderOutsideTheBaseIsRefused() throws {
        try watch("/usr")
        XCTAssertEqual(context.errors, ["watch: /usr: only folders under \(base.path) can be watched"])
        XCTAssertEqual(launcher.launches, [])
    }

    func test_aFileIsNotAFolder() throws {
        try watch(base.appendingPathComponent("top.c").path)
        XCTAssertEqual(context.errors.count, 1)
        XCTAssertTrue(context.errors[0].contains("no such folder"), "\(context.errors)")
        XCTAssertEqual(launcher.launches, [])
    }

    func test_aFolderWithSpaces() throws {
        try watch("my dir")
        XCTAssertEqual(watchedFolder, "my dir")
        try watch(base.path + "/my dir")
        XCTAssertEqual(watchedFolder, "my dir")
    }
}

// MARK: - build: a folder on disk, then the same folder in every step

/// `build <folder>` reads its folder once, as `push` reads one, and pushes, follows and
/// exports that one folder; and a path with a space in it — the base's, the folder's, the
/// destination's — stays one path through every step.
final class BuildPathArgumentTests: XCTestCase {

    private var connection: InProcessConnection!
    private var interpreter: CommandInterpreter!
    private var base: URL!
    private var scratch: [URL] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared = DataObjectStore(storeRoot: Self.temporaryFolder())
        try start(baseNamed: "base")
    }

    override func tearDownWithError() throws {
        BuildEngine.shared = nil
        connection = nil
        interpreter = nil
        for folder in scratch {
            try? FileManager.default.removeItem(at: folder)
        }
        try super.tearDownWithError()
    }

    private static func temporaryFolder() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-cli-tests/\(UUID().uuidString)", isDirectory: true)
    }

    /// A base named `name` holding `app/src/main.c` and `src/main.c`, and an engine over it.
    private func start(baseNamed name: String) throws {
        let parent = Self.temporaryFolder()
        scratch.append(parent)
        base = parent.appendingPathComponent(name, isDirectory: true)
        for folder in ["src", "app/src"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(folder), withIntermediateDirectories: true)
            try "int main(void) { return 0; }".write(to: base.appendingPathComponent("\(folder)/main.c"),
                                                     atomically: true, encoding: .utf8)
        }
        let database = try DatabaseLayer()
        let engine   = try BuildEngine(database: database, startProcessingLoop: false)
        BuildEngine.shared = engine
        let handler  = RequestHandler(engine: engine, database: database, databasePath: "/tmp/test-graph.sqlite",
                                      engineConfigurationFile: URL(fileURLWithPath: "/tmp/test-semel.engine.config"))
        connection   = InProcessConnection(handler: handler)
        interpreter  = CommandInterpreter(connection: connection, baseDirectory: base.path)
    }

    /// A product at `output:/<folder>/lib.a`, wired to a static file standing in for its
    /// builder.
    private func publishProduct(in folder: String) throws {
        _ = try BuildEngine.shared.inputFileSystem.ensureEntirePathExistsAsFolders(Path("stand-in"), pinned: true)
        let (source, _) = try GraphSpecNode.staticFile(at: "input:/stand-in/lib.a").findOrCreateMatchingNode()
        _ = try XCTUnwrap(source.nodeAsAny() as? StaticFile).replaceContent(try "archive".intern())
        let product = GraphSpecNode(OutputFile.self, properties: [OutputFile.pathProperty: "output:/\(folder)/lib.a"],
                                    inputs: [OutputFile.inputPort: ["product": .staticFile(at: "input:/stand-in/lib.a")]])
        _ = try product.findOrCreateMatchingNode()
    }

    private func exported(_ path: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try? String(contentsOf: path, encoding: .utf8), "archive", "nothing exported to \(path.path)",
                       file: file, line: line)
    }

    /// From `app`, `build src` is `app/src`: pushed, and its products exported, as one folder.
    func test_aFolderReadFromTheCurrentDirectoryIsTheOneExported() throws {
        try publishProduct(in: "app/src")
        interpreter.currentDirectoryPath = Path("app")

        interpreter.handleCommand(verb: "build", arguments: ["src"])

        XCTAssertNotNil(try BuildEngine.shared.inputFileSystem.childNode(path: "app/src/main.c"))
        XCTAssertNil(try BuildEngine.shared.inputFileSystem.childNode(path: "src/main.c"))
        exported(base.appendingPathComponent("semel-out/app/src/lib.a"))
        XCTAssertEqual(interpreter.errorsReported, 0)
        XCTAssertEqual(interpreter.currentDirectoryPath, Path("app"), "the session's directory is its own again")
    }

    func test_anAbsoluteFolderUnderTheBaseIsBuilt() throws {
        try publishProduct(in: "app/src")
        interpreter.currentDirectoryPath = Path("src")

        interpreter.handleCommand(verb: "build", arguments: [base.appendingPathComponent("app/src").path])

        exported(base.appendingPathComponent("semel-out/app/src/lib.a"))
        XCTAssertEqual(interpreter.errorsReported, 0)
    }

    func test_aFolderOutsideTheBaseIsRefused() throws {
        XCTAssertEqual(interpreter.handleCommand(verb: "build", arguments: [".."]), .failed)
        XCTAssertEqual(interpreter.handleCommand(verb: "build", arguments: ["/usr"]), .failed)
        XCTAssertNil(try BuildEngine.shared.inputFileSystem.childNode(path: "src"))
    }

    /// The default export folder is under the base, so a base with a space in its name
    /// puts one in the destination.
    func test_aBaseWithASpaceExportsToItsDefaultFolder() throws {
        try start(baseNamed: "my base")
        try publishProduct(in: "src")

        interpreter.handleCommand(verb: "build", arguments: ["src"])

        exported(base.appendingPathComponent("semel-out/src/lib.a"))
        XCTAssertEqual(interpreter.errorsReported, 0)
    }

    func test_aDestinationWithASpaceIsOneDestination() throws {
        try publishProduct(in: "src")
        let destination = Self.temporaryFolder().appendingPathComponent("with space")
        scratch.append(destination.deletingLastPathComponent())

        interpreter.handleCommand(verb: "build", arguments: ["src", "--into", destination.path])

        exported(destination.appendingPathComponent("lib.a"))
        XCTAssertEqual(interpreter.errorsReported, 0)
    }

    /// Typed at the prompt, a quoted path is one argument too.
    func test_aQuotedFolderWithASpaceAtThePrompt() throws {
        try FileManager.default.createDirectory(at: base.appendingPathComponent("my app"), withIntermediateDirectories: true)
        try "int x;".write(to: base.appendingPathComponent("my app/main.c"), atomically: true, encoding: .utf8)
        try publishProduct(in: "my app")

        interpreter.handleCommand("build \"my app\"")

        XCTAssertNotNil(try BuildEngine.shared.inputFileSystem.childNode(path: "my app/main.c"))
        exported(base.appendingPathComponent("semel-out/my app/lib.a"))
        XCTAssertEqual(interpreter.errorsReported, 0)
    }
}
