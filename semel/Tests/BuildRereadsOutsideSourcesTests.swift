//
//  BuildRereadsOutsideSourcesTests.swift
//  SemelCLITests
//
//  B-110 residual 1. `build <folder>` keeps current the sources outside the folder that
//  the folder's formulas read: a file or a folder beside it, pushed once by the follow and
//  changed on disk since, is pushed again, named with the formula that reads it — and a
//  file nothing in the build reads is left alone. A live loop, because what is read is
//  what the settled graph is wired to.
//

@testable import SemelCLI
@testable import SemelCore
import Foundation
import SemelNodeKit
import SemelProtocol
import SemelServer
import XCTest

final class BuildRereadsOutsideSourcesTests: XCTestCase {

    private var engine: BuildEngine!
    private var interpreter: CommandInterpreter!
    private var externalRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared = DataObjectStore(storeRoot: makeTempDirectory())
        externalRoot = makeTempDirectory()
        for folder in ["hello", "shared"] {
            try FileManager.default.createDirectory(at: externalRoot.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
        }
        let database = try DatabaseLayer()
        engine = try BuildEngine(database: database, startProcessingLoop: false)
        try TypeRegistry.register(types: [NameLister.self])
        BuildEngine.shared = engine
        engine.startProcessingLoop()
        let handler = RequestHandler(engine: engine, database: database, databasePath: "/tmp/test-graph.sqlite",
                                     engineConfigurationFile: URL(fileURLWithPath: "/tmp/test-semel.engine.config"))
        interpreter = CommandInterpreter(connection: InProcessConnection(handler: handler),
                                         baseDirectory: externalRoot.path)
        _ = try interpreter.connect()
        engine.waitUntilIdleBlocking()
    }

    override func tearDown() {
        engine.stopProcessingLoop()
        engine = nil
        BuildEngine.shared = nil
        interpreter = nil
        super.tearDown()
    }

    private func makeTempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("semel-cli-tests/\(UUID().uuidString)", isDirectory: true)
    }

    private func write(_ relativePath: String, _ text: String) throws {
        try text.write(to: externalRoot.appendingPathComponent(relativePath), atomically: true, encoding: .utf8)
    }

    /// Runs `build hello` with `arguments`, exporting into a fresh folder, and hands back
    /// what it printed and where it exported.
    private func buildHello(_ arguments: String = "") -> (lines: [String], destination: URL) {
        let destination = makeTempDirectory()
        var lines: [String] = []
        interpreter.output = { lines.append($0) }
        interpreter.handleCommand("build hello --into \(destination.path) \(arguments)".trimmingCharacters(in: .whitespaces))
        interpreter.output = { _ in }
        return (lines, destination)
    }

    private func exported(_ name: String, in destination: URL) -> String? {
        try? String(contentsOf: destination.appendingPathComponent(name), encoding: .utf8)
    }

    // MARK: - A file beside the folder

    /// A formula in `hello/` whose one product is the `a.` settings of a config beside the
    /// folder, and a second config beside it that nothing reads, pushed by hand.
    private func buildAFormulaReadingAConfigBesideItsFolder() throws {
        try write("shared.config", "a.one=1\n")
        try write("unread.config", "b.one=1\n")
        try write("hello/hello.fmla", """
            product 'out.txt' = ConfigFilter(prefix: 'a', input: ['config': StaticFile(path: <../shared.config>).output]).output
            """)
        interpreter.handleCommand("push unread.config")
        let first = buildHello()
        XCTAssertEqual(exported("out.txt", in: first.destination), "one=1",
                       "precondition: the first build follows the config in\n\(first.lines.joined(separator: "\n"))")
    }

    func test_aChangedFileTheFormulaReadsOutsideTheFolderIsPushedAgain() throws {
        try buildAFormulaReadingAConfigBesideItsFolder()
        try write("shared.config", "a.one=2\n")

        let second = buildHello()

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertEqual(exported("out.txt", in: second.destination), "one=2", transcript)
        let reason = try XCTUnwrap(second.lines.firstIndex(of: "hello/hello.fmla reads ../shared.config, which has changed"),
                                   transcript)
        XCTAssertEqual(second.lines[reason + 1], "Push file: shared.config", transcript)
        XCTAssertEqual(interpreter.errorsReported, 0, transcript)
    }

    func test_anUnchangedFileTheFormulaReadsIsNeitherPushedNorNamed() throws {
        try buildAFormulaReadingAConfigBesideItsFolder()

        let second = buildHello()

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertFalse(transcript.contains("shared.config"), transcript)
        XCTAssertEqual(exported("out.txt", in: second.destination), "one=1", transcript)
    }

    func test_aChangedFileNothingInTheBuildReadsStaysAsItWasPushed() throws {
        try buildAFormulaReadingAConfigBesideItsFolder()
        try write("shared.config", "a.one=2\n")
        try write("unread.config", "b.one=2\n")

        let second = buildHello()

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertFalse(transcript.contains("unread.config"), transcript)
        let unread = try XCTUnwrap(try engine.inputFileSystem.childNode(path: "unread.config")?.nodeAsAny() as? StaticFile)
        guard case .value(let held)? = try unread.read() else {
            return XCTFail("the file pushed by hand is still held")
        }
        XCTAssertEqual(try held.resolveAsString(), "b.one=1\n", "a build of hello does not push what hello does not read")
    }

    func test_noFollowLeavesAChangedFileOutsideTheFolderAlone() throws {
        try buildAFormulaReadingAConfigBesideItsFolder()
        try write("shared.config", "a.one=2\n")

        let second = buildHello("--no-follow")

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertFalse(transcript.contains("shared.config"), transcript)
        XCTAssertEqual(exported("out.txt", in: second.destination), "one=1", transcript)
    }

    func test_aFileGoneFromDiskStaysHeld() throws {
        try buildAFormulaReadingAConfigBesideItsFolder()
        try FileManager.default.removeItem(at: externalRoot.appendingPathComponent("shared.config"))

        let second = buildHello()

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertEqual(exported("out.txt", in: second.destination), "one=1", "a push only adds\n\(transcript)")
        XCTAssertEqual(interpreter.errorsReported, 0, transcript)
    }

    // MARK: - A folder beside the folder

    /// A formula in `hello/` whose product is the tree of a folder beside it.
    private func buildAFormulaReadingAFolderBesideItsFolder() throws {
        try write("shared/one.txt", "one\n")
        try write("hello/hello.fmla", """
            product 'copy/' = FolderTreeBuilder(folder: ['shared': Folder(path: <../shared>).manifest]).files
            """)
        let first = buildHello()
        XCTAssertEqual(exported("copy/one.txt", in: first.destination), "one\n",
                       "precondition: the first build follows the folder in\n\(first.lines.joined(separator: "\n"))")
    }

    func test_aFileAddedToAFolderTheFormulaReadsIsPushedWithTheFolder() throws {
        try buildAFormulaReadingAFolderBesideItsFolder()
        try write("shared/two.txt", "two\n")

        let second = buildHello()

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertEqual(exported("copy/two.txt", in: second.destination), "two\n", transcript)
        XCTAssertTrue(second.lines.contains("hello/hello.fmla reads ../shared, which has changed"), transcript)
        XCTAssertTrue(second.lines.contains("Push file: shared/two.txt"), transcript)
        XCTAssertTrue(second.lines.contains("Push file: shared/one.txt [no change]"),
                      "only what differs is sent\n\(transcript)")
    }

    func test_aFileChangedInAFolderTheFormulaReadsIsPushedAgain() throws {
        try buildAFormulaReadingAFolderBesideItsFolder()
        try write("shared/one.txt", "one, again\n")

        let second = buildHello()

        XCTAssertEqual(exported("copy/one.txt", in: second.destination), "one, again\n",
                       second.lines.joined(separator: "\n"))
    }

    // MARK: - How far it reaches

    /// Two projects, each reading a config of its own beside it: a build of one keeps its
    /// own current and leaves the other's alone, though one finder holds both builders.
    func test_aFileAnotherProjectReadsIsNotPushedByThisBuild() throws {
        try buildAFormulaReadingAConfigBesideItsFolder()
        try FileManager.default.createDirectory(at: externalRoot.appendingPathComponent("other"),
                                                withIntermediateDirectories: true)
        try write("other.config", "a.one=1\n")
        try write("other/other.fmla", """
            product 'out.txt' = ConfigFilter(prefix: 'a', input: ['config': StaticFile(path: <../other.config>).output]).output
            """)
        interpreter.handleCommand("build other")
        XCTAssertEqual(interpreter.errorsReported, 0, "precondition: the other project builds")
        try write("other.config", "a.one=2\n")
        try write("shared.config", "a.one=2\n")

        let second = buildHello()

        let transcript = second.lines.joined(separator: "\n")
        XCTAssertTrue(second.lines.contains("Push file: shared.config"), transcript)
        XCTAssertFalse(transcript.contains("other.config"), transcript)
    }

    /// A formula that lists the folder its own folder is in: the build of the inner one
    /// does not become a push of the outer one, whatever has appeared there.
    func test_aFolderContainingTheBuiltFolderIsNotPushedWhole() throws {
        try FileManager.default.createDirectory(at: externalRoot.appendingPathComponent("outer/inner"),
                                                withIntermediateDirectories: true)
        try write("outer/beside.txt", "beside\n")
        try write("outer/inner/inner.fmla", """
            product 'names.txt' = NameLister(folder: ['outer': Folder(path: <..>).manifest]).output
            """)
        interpreter.handleCommand("build outer/inner")
        XCTAssertEqual(interpreter.errorsReported, 0, "precondition: the first build is clean")
        try write("outer/beside.txt", "beside, again\n")
        try write("outer/appeared.txt", "appeared\n")
        var lines: [String] = []
        interpreter.output = { lines.append($0) }

        interpreter.handleCommand("build outer/inner")

        let transcript = lines.joined(separator: "\n")
        XCTAssertFalse(transcript.contains("beside.txt"), transcript)
        XCTAssertFalse(transcript.contains("appeared.txt"), transcript)
        XCTAssertFalse(transcript.contains("which has changed"), transcript)
        XCTAssertEqual(interpreter.errorsReported, 0, transcript)
    }
}

/// A node that reads a folder's manifest and publishes it: something for a product to be
/// made of that reads a folder's names and none of its files.
private struct NameLister: Node {
    static let kind: UInt = 987_151

    static let folder = "folder"
    static let output = "output"

    var thisNode: NodeRecord

    init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    static let descriptor = NodeDescriptor(inputPorts: [.required(folder)], outputPorts: [output], cachesOutputs: false)

    func process(input: ProcessInput) throws -> ProcessOutput {
        .init(outputValues: [Self.output: .value(try input.onlyWire(onRequiredPort: Self.folder).value.expectValue())],
              inputWireSpecs: [:])
    }
}
