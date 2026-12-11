//
//  IgnoredPathPushTests.swift
//  SemelCLITests
//
//  `.semelignore`: a push leaves out what the file names, as though it were not on disk,
//  takes out of `input:` what the server holds of it, and the engine's roots agree with
//  the client's fold, so the next push finds nothing to send. What is taken out is given
//  back by the object store. Over `InProcessConnection` with a live processing loop, so
//  the roots compared are the ones the engine folds.
//

@testable import SemelCLI
@testable import SemelCore
import Foundation
import SemelDatabaseModels
import SemelNodeKit
import SemelProtocol
import SemelServer
import XCTest

final class IgnoredPathPushTests: XCTestCase {

    private var engine: BuildEngine!
    private var interpreter: CommandInterpreter!
    private var externalRoot: URL!
    private var storeRoot: URL!
    private var lines: [String] = []

    private let mapping = "tree/android/mappings/41/mapping.txt"
    private let mappingText = "a symbol map no build reads\n"

    override func setUpWithError() throws {
        try super.setUpWithError()
        storeRoot = makeTempDirectory()
        DataObjectStore.shared = DataObjectStore(storeRoot: storeRoot)
        externalRoot = makeTempDirectory()

        try write("tree/android/src/Main.kt", "fun main() {}\n")
        try write("tree/README", "readme\n")
        try write(mapping, mappingText)
        try write("tree/android/mappings/42/mapping.txt", "another symbol map\n")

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
    }

    override func tearDown() {
        engine.waitUntilIdleBlocking()
        engine.stopProcessingLoop()
        engine = nil
        BuildEngine.shared = nil
        interpreter = nil
        try? FileManager.default.removeItem(at: externalRoot)
        try? FileManager.default.removeItem(at: storeRoot)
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

    private func run(_ command: String) {
        lines = []
        interpreter.handleCommand(command)
        engine.waitUntilIdleBlocking()
    }

    private var transcript: String {
        lines.joined(separator: "\n")
    }

    /// Whether `input:` holds a file with content, or a folder, at `path`.
    private func holds(_ path: String) throws -> Bool {
        guard let node = try engine.inputFileSystem.childNode(path: Path(path)) else {
            return false
        }
        guard node.kind == StaticFile.kind else {
            guard node.kind == Folder.kind else {
                return false
            }
            return try node.readFromOutputPort(Folder.pinnedOutputPort).isValue
        }
        return try node.readFromOutputPort(StaticFile.outputPort).isValue
    }

    /// The folder's two roots as the engine folds them: the whole one a push compares, and
    /// the pushed one a lock is checked against.
    private func engineRoots(of folder: String) throws -> (whole: DataObjectHash, pushed: DataObjectHash) {
        let node = try XCTUnwrap(try engine.inputFileSystem.childNode(path: Path(folder)))
        return (try node.readFromOutputPort(Folder.contentRootOutputPort).expectValue(),
                try node.readFromOutputPort(Folder.pushedContentRootOutputPort).expectValue())
    }

    /// The engine folds what the client's walk of the disk folds, line for line: the push
    /// after this one would find the roots equal and send nothing.
    private func assertTheEngineAgreesWithTheDisk(file: StaticString = #filePath, line: UInt = #line) throws {
        let onDisk = try XCTUnwrap(FolderOnDisk.read(Path("tree"), under: externalRoot.path).contentRoot)
        let held = try engineRoots(of: "tree")
        XCTAssertEqual(held.whole, onDisk, "the root a push compares", file: file, line: line)
        XCTAssertEqual(held.pushed, onDisk, "the root a lock is checked against", file: file, line: line)
    }

    /// The push after an agreeing one changes nothing and says nothing of what is left out.
    private func assertTheNextPushSendsNothing(file: StaticString = #filePath, line: UInt = #line) {
        run("push tree")
        let changed = lines.filter { $0.hasPrefix("Push file: ") && !$0.hasSuffix(" [no change]") }
        XCTAssertEqual(changed, [], transcript, file: file, line: line)
        XCTAssertTrue(lines.contains("Push file: tree/README [no change]"), transcript, file: file, line: line)
        XCTAssertFalse(lines.contains { $0.hasPrefix("Taking out") || $0.hasPrefix("Not on disk") }, transcript,
                       file: file, line: line)
    }

    // MARK: - A push

    /// What the file names never reaches `input:`; the file does, and the engine's roots
    /// are the client's.
    func test_aPushLeavesOutWhatTheFileNamesAndPushesTheFile() throws {
        try write("tree/android/.semelignore", "# release symbol maps\nmappings/\n")

        run("push tree")

        XCTAssertFalse(lines.contains { $0.hasPrefix(ErrorMark.glyph) }, transcript)
        XCTAssertTrue(try holds("tree/android/.semelignore"))
        XCTAssertTrue(try holds("tree/android/src/Main.kt"))
        XCTAssertFalse(try holds("tree/android/mappings"))
        XCTAssertFalse(try holds(mapping))
        try assertTheEngineAgreesWithTheDisk()
        assertTheNextPushSendsNothing()
    }

    /// What was pushed before a line named it is taken out by the next push of its folder,
    /// in the push's batch, and said to be; the roots then agree.
    func test_whatALineNamesAfterItWasPushedIsTakenOutByTheNextPush() throws {
        run("push tree")
        XCTAssertTrue(try holds(mapping))

        try write("tree/android/.semelignore", "mappings/\n")
        run("push tree")

        XCTAssertTrue(lines.contains("Taking out 1 folder a .semelignore leaves out: tree/android/mappings/"), transcript)
        XCTAssertFalse(try holds("tree/android/mappings"))
        XCTAssertFalse(try holds(mapping))
        XCTAssertTrue(try holds("tree/android/.semelignore"))
        try assertTheEngineAgreesWithTheDisk()
        assertTheNextPushSendsNothing()
    }

    /// A pattern that names the files and not their folders: the folders are on disk with
    /// nothing a push sends, and what the server holds below them goes with them.
    func test_aFolderHoldingOnlyWhatIsLeftOutGoesWithIt() throws {
        run("push tree")

        try write("tree/.semelignore", "mapping.txt\n")
        run("push tree")

        XCTAssertTrue(lines.contains("Taking out 1 folder a .semelignore leaves out: tree/android/mappings/"), transcript)
        XCTAssertFalse(try holds("tree/android/mappings"))
        try assertTheEngineAgreesWithTheDisk()
        assertTheNextPushSendsNothing()
    }

    /// A line taken away lets the next push send what it named.
    func test_whatALineNoLongerNamesIsPushedAgain() throws {
        try write("tree/android/.semelignore", "mappings/\n")
        run("push tree")
        XCTAssertFalse(try holds(mapping))

        try write("tree/android/.semelignore", "# nothing left out\n")
        run("push tree")

        XCTAssertTrue(try holds(mapping))
        try assertTheEngineAgreesWithTheDisk()
    }

    /// `put` mirrors the disk as a push sees it: what is left out is taken out, and is not
    /// something a push cannot send, so nothing is refused.
    func test_putTakesOutWhatIsLeftOutAndRefusesNothing() throws {
        run("push tree")
        try write("tree/android/.semelignore", "mappings/\n")

        run("put tree")

        XCTAssertFalse(lines.contains { $0.contains("nothing was put") }, transcript)
        XCTAssertFalse(try holds(mapping))
        try assertTheEngineAgreesWithTheDisk()
    }

    /// A path named outright that a file leaves out is said to be, with the line; one the
    /// server holds is taken out.
    func test_aPathNamedOutrightThatIsLeftOutIsSaidToBe() throws {
        try write("tree/android/.semelignore", "# maps\nmappings/\n")

        run("push \(mapping)")

        XCTAssertTrue(lines.contains("\(ErrorMark.glyph) push: \(mapping): left out by tree/android/.semelignore line 2: mappings/"),
                      transcript)
        XCTAssertFalse(try holds(mapping))
    }

    /// A line outside the syntax refuses the push whole, naming the file, the line and why.
    func test_aMalformedFileRefusesThePush() throws {
        try write("tree/android/.semelignore", "mappings/\n!mappings/42/\n")

        run("push tree")

        XCTAssertTrue(lines.contains("\(ErrorMark.glyph) push: tree/android/.semelignore: line 2: '!mappings/42/' starts "
                                     + "with '!', and a .semelignore leaves paths out only: no line brings one back; "
                                     + "nothing was sent"), transcript)
        XCTAssertFalse(try holds("tree/README"))
    }

    // MARK: - The store gives the bytes back

    /// Pushed, then left out: once the push has taken it out, nothing in the graph names
    /// the file's bytes, and a collection removes them. The removal counts them as let go,
    /// which is what makes the collector walk the store at the next idle.
    func test_whatIsLeftOutIsCollected() throws {
        run("push tree")
        let hash = Sha256.hash(Data(mappingText.utf8))
        XCTAssertTrue(DataObjectStore.shared.exists(hash: hash))
        _ = try engine.collectUnreferencedObjects(olderThan: 0)
        XCTAssertTrue(DataObjectStore.shared.exists(hash: hash), "held, the bytes are kept")
        let letGoBefore = DataObjectStore.shared.bytesLetGo

        try write("tree/android/.semelignore", "mappings/\n")
        run("push tree")
        XCTAssertFalse(try holds(mapping), transcript)
        XCTAssertGreaterThanOrEqual(DataObjectStore.shared.bytesLetGo - letGoBefore, mappingText.utf8.count)

        _ = try engine.collectUnreferencedObjects(olderThan: 0)
        XCTAssertFalse(DataObjectStore.shared.exists(hash: hash), "the bytes of what is left out are given back")
        XCTAssertTrue(DataObjectStore.shared.exists(hash: Sha256.hash(Data("fun main() {}\n".utf8))),
                      "what is still pushed is kept")
    }
}

private extension NodeValue {
    var isValue: Bool {
        guard case .value = self else {
            return false
        }
        return true
    }
}
