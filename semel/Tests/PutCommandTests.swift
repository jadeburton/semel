//
//  PutCommandTests.swift
//  SemelCLITests
//
//  `put`: a push that also takes out, in its own batch, what the input file system holds
//  where the push looked and the disk no longer has. Over `InProcessConnection` with a live
//  processing loop, so what is held afterwards is what the engine holds.
//

@testable import SemelCLI
@testable import SemelCore
import Foundation
import SemelDatabaseModels
import SemelNodeKit
import SemelProtocol
import SemelServer
import XCTest

final class PutCommandTests: XCTestCase {

    private var engine: BuildEngine!
    private var interpreter: CommandInterpreter!
    private var externalRoot: URL!
    private var lines: [String] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared = DataObjectStore(storeRoot: makeTempDirectory())
        externalRoot = makeTempDirectory()

        try write("tree/App/main.swift", "print(1)\n")
        try write("tree/App/other.swift", "let other = 2\n")
        try write("tree/Old/gone.swift", "let gone = 3\n")
        try write("tree/Old/Deeper/also.swift", "let also = 4\n")

        let database = try DatabaseLayer()
        engine = try BuildEngine(database: database, startProcessingLoop: false)
        BuildEngine.shared = engine
        engine.startProcessingLoop()
        let handler = RequestHandler(engine: engine, database: database, databasePath: "/tmp/test-graph.sqlite",
                                     engineConfigurationFile: URL(fileURLWithPath: "/tmp/test-semel.engine.config"))
        interpreter = CommandInterpreter(connection: InProcessConnection(handler: handler), baseDirectory: externalRoot.path)
        interpreter.output = { [weak self] line in self?.lines.append(line) }
        _ = try interpreter.connect()
        engine.waitUntilIdleBlocking()

        run("push tree")
        XCTAssertTrue(try holds("tree/Old/gone.swift"), "\(lines)")
    }

    override func tearDown() {
        engine.stopProcessingLoop()
        engine = nil
        BuildEngine.shared = nil
        interpreter = nil
        try? FileManager.default.removeItem(at: externalRoot)
        super.tearDown()
    }

    private func makeTempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-cli-tests/\(UUID().uuidString)", isDirectory: true)
    }

    private func write(_ relativePath: String, _ text: String) throws {
        let url = externalRoot.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        chmod(url.path, 0o644)
    }

    private func delete(_ relativePath: String) throws {
        try FileManager.default.removeItem(at: externalRoot.appendingPathComponent(relativePath))
    }

    private func run(_ command: String) {
        lines = []
        interpreter.handleCommand(command)
        engine.waitUntilIdleBlocking()
    }

    /// Whether `input:` holds a file with content, or a folder, at `path`.
    private func holds(_ path: String) throws -> Bool {
        guard let node = try engine.inputFileSystem.childNode(path: Path(path)) else {
            return false
        }
        guard node.kind == StaticFile.kind else {
            return node.kind == Folder.kind
        }
        guard case .value = try node.readFromOutputPort(StaticFile.outputPort) else {
            return false
        }
        return true
    }

    // MARK: - A folder

    /// A file and a folder gone from the disk are taken out, a file new on the disk is
    /// pushed, and nothing is reported kept.
    func test_aPutOfAFolderTakesOutWhatTheDiskNoLongerHas() throws {
        try delete("tree/App/main.swift")
        try delete("tree/Old")
        try write("tree/App/new.swift", "let new = 5\n")

        run("put tree")

        XCTAssertTrue(lines.contains("Taking out 1 file and 1 folder the disk no longer has: tree/Old/, tree/App/main.swift"),
                      "\(lines)")
        XCTAssertFalse(lines.contains { $0.hasPrefix("Not on disk, kept") }, "\(lines)")
        XCTAssertFalse(try holds("tree/App/main.swift"))
        XCTAssertFalse(try holds("tree/Old"))
        XCTAssertFalse(try holds("tree/Old/Deeper/also.swift"))
        XCTAssertTrue(try holds("tree/App/other.swift"))
        XCTAssertTrue(try holds("tree/App/new.swift"))
    }

    /// The same change pushed keeps what the disk lost: `push` only adds.
    func test_aPushOfTheSameChangeKeepsWhatTheDiskNoLongerHas() throws {
        try delete("tree/App/main.swift")

        run("push tree")

        XCTAssertTrue(lines.contains("Not on disk, kept: tree/App/main.swift (push only adds; rm removes it)"), "\(lines)")
        XCTAssertTrue(try holds("tree/App/main.swift"))
    }

    /// A tree the disk still has as it was pushed: nothing to take out, nothing said of it.
    func test_aPutOfAnUnchangedFolderTakesOutNothing() throws {
        run("put tree")

        XCTAssertFalse(lines.contains { $0.hasPrefix("Taking out") }, "\(lines)")
        XCTAssertTrue(try holds("tree/Old/gone.swift"))
    }

    /// Only below what the put names: a file gone from a folder it does not reach stays.
    func test_aPutOfOneFolderLeavesTheRestOfTheTree() throws {
        try delete("tree/App/main.swift")
        try delete("tree/Old/gone.swift")

        run("put tree/Old")

        XCTAssertFalse(try holds("tree/Old/gone.swift"), "\(lines)")
        XCTAssertTrue(try holds("tree/App/main.swift"))
    }

    // MARK: - A path named outright

    /// A file or a folder named outright and gone from the disk is taken out, though the
    /// disk has nothing there to push.
    func test_aPutOfAPathGoneFromTheDiskTakesItOut() throws {
        try delete("tree/App/main.swift")
        try delete("tree/Old")

        run("put tree/App/main.swift tree/Old")

        XCTAssertTrue(lines.contains("Taking out 1 file and 1 folder the disk no longer has: tree/App/main.swift, tree/Old/"),
                      "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("no such file or directory") }, "\(lines)")
        XCTAssertFalse(try holds("tree/App/main.swift"))
        XCTAssertFalse(try holds("tree/Old"))
        XCTAssertTrue(try holds("tree/App/other.swift"))
    }

    /// A path neither the disk nor the server has is an error, as it is for `push`.
    func test_aPutOfAPathNeitherSideHoldsSaysSo() throws {
        run("put tree/Nowhere/missing.swift")

        XCTAssertTrue(lines.contains { $0.contains("put: tree/Nowhere/missing.swift: no such file or directory") },
                      "\(lines)")
    }

    // MARK: - One batch

    /// Inside a batch the user opened, the removal waits for the commit with the push.
    func test_aPutInsideABatchTakesOutAtTheCommit() throws {
        try delete("tree/Old")

        // The engine is not idle while a batch is open, so nothing waits for it until the
        // commit.
        lines = []
        interpreter.handleCommand("begin")
        interpreter.handleCommand("put tree")
        XCTAssertTrue(lines.contains { $0.hasPrefix("Taking out 1 folder the disk no longer has") }, "\(lines)")
        run("commit")

        XCTAssertFalse(try holds("tree/Old"), "\(lines)")
        XCTAssertTrue(try holds("tree/App/main.swift"))
    }

    // MARK: - The base

    /// `put .` mirrors the whole base: a file gone from its top level is taken out too,
    /// which a wildcard over what the disk holds could never name.
    func test_aPutOfTheBaseTakesOutWhatItsTopLevelNoLongerHas() throws {
        try write("README", "read me\n")
        run("push README")
        XCTAssertTrue(try holds("README"), "\(lines)")
        try delete("README")
        try delete("tree/Old")

        run("put .")

        XCTAssertTrue(lines.contains("Taking out 1 file and 1 folder the disk no longer has: README, tree/Old/"), "\(lines)")
        XCTAssertFalse(try holds("README"))
        XCTAssertFalse(try holds("tree/Old"))
        XCTAssertTrue(try holds("tree/App/main.swift"))
    }

    // MARK: - What a push cannot send

    /// A folder holding a build's export folder is not mirrored: the push leaves the export
    /// folder out, so the put could not say what is there. Nothing is sent or taken out.
    func test_aPutOfTheBaseHoldingTheExportFolderIsRefused() throws {
        try write("\(CommandInterpreter.defaultExportFolder)/tree/App", "built\n")
        try delete("tree/Old")
        try write("tree/App/new.swift", "let new = 5\n")

        run("put .")

        XCTAssertTrue(lines.contains { $0.hasSuffix("put: . holds what a push cannot send: \(CommandInterpreter.defaultExportFolder)/ "
                                                    + "(a build's export folder); nothing was put") }, "\(lines)")
        XCTAssertTrue(try holds("tree/Old/gone.swift"))
        XCTAssertFalse(try holds("tree/App/new.swift"))
    }

    /// An export folder a build was told to put inside the tree counts as the default one.
    func test_aPutOfAFolderHoldingAnExportFolderInsideItIsRefused() throws {
        interpreter.excludeFromPush("tree/Products")
        try write("tree/Products/App", "built\n")
        try delete("tree/Old")

        run("put tree")

        XCTAssertTrue(lines.contains { $0.hasSuffix("put: tree holds what a push cannot send: tree/Products/ (a build's export folder); "
                                                    + "nothing was put") }, "\(lines)")
        XCTAssertTrue(try holds("tree/Old/gone.swift"))
    }

    /// A named pipe and a link to nothing are left out of every push; a put names them all
    /// and refuses.
    func test_aPutOfAFolderHoldingAPipeAndABrokenLinkIsRefused() throws {
        XCTAssertEqual(mkfifo(externalRoot.appendingPathComponent("tree/App/pipe").path, 0o644), 0)
        try FileManager.default.createSymbolicLink(atPath: externalRoot.appendingPathComponent("tree/App/broken").path,
                                                   withDestinationPath: "nowhere.swift")
        try delete("tree/Old")

        run("put tree")

        XCTAssertTrue(lines.contains { $0.hasSuffix("put: tree holds what a push cannot send: tree/App/broken (a link to nothing), "
                                                    + "tree/App/pipe (neither a file nor a folder); nothing was put") }, "\(lines)")
        XCTAssertTrue(try holds("tree/Old/gone.swift"))
    }

    /// A folder the disk will not list would read as empty, and everything held below it
    /// would be taken out.
    func test_aPutOfAFolderHoldingOneThatCannotBeListedIsRefused() throws {
        let unlisted = externalRoot.appendingPathComponent("tree/Old/Deeper").path
        chmod(unlisted, 0o000)
        defer { chmod(unlisted, 0o755) }

        run("put tree")

        XCTAssertTrue(lines.contains { $0.hasSuffix("put: tree holds what a push cannot send: tree/Old/Deeper/ (a folder that cannot be "
                                                    + "listed); nothing was put") }, "\(lines)")
        XCTAssertTrue(try holds("tree/Old/Deeper/also.swift"))
    }

    /// A push of the same folder goes on as it always has, leaving them out without comment.
    func test_aPushOfAFolderHoldingWhatItCannotSendStillPushes() throws {
        XCTAssertEqual(mkfifo(externalRoot.appendingPathComponent("tree/App/pipe").path, 0o644), 0)
        try write("tree/App/new.swift", "let new = 5\n")

        run("push tree")

        XCTAssertTrue(try holds("tree/App/new.swift"), "\(lines)")
        XCTAssertFalse(lines.contains { $0.contains("cannot send") }, "\(lines)")
    }
}
