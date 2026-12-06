//
//  NonConvergenceBuildTests.swift
//  SemelCLITests
//
//  B-133. What `build` shows when a node's demands alternate with what they cause: the
//  build ends, the node is named with what it asks for and lets go of, and everything the
//  node does not reach is built. A live loop, because the alternation is the scheduler's
//  to notice: each half of it is an ordinary run.
//

@testable import SemelCLI
@testable import SemelCore
import Foundation
import SemelNodeKit
import SemelProtocol
import SemelServer
import XCTest

final class NonConvergenceBuildTests: XCTestCase {

    private var engine: BuildEngine!
    private var interpreter: CommandInterpreter!
    private var externalRoot: URL!

    /// Long enough for a loaded machine to settle a graph of a dozen nodes, and short
    /// beside a build that never ends.
    private let buildTimeout: TimeInterval = 60

    override func setUpWithError() throws {
        try super.setUpWithError()
        DataObjectStore.shared = DataObjectStore(storeRoot: makeTempDirectory())
        externalRoot = makeTempDirectory()
        try FileManager.default.createDirectory(at: externalRoot.appendingPathComponent("src/probe"),
                                                withIntermediateDirectories: true)
        let database = try DatabaseLayer()
        engine = try BuildEngine(database: database, startProcessingLoop: false)
        try TypeRegistry.register(types: [DemandFlipper.self])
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

    /// Runs `command` and says whether it returned within the timeout. A build over a
    /// graph that does not settle never returns, so it runs on a thread of its own.
    private func finishes(_ command: String) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        let interpreter = interpreter
        Thread.detachNewThread {
            interpreter?.handleCommand(command)
            finished.signal()
        }
        return finished.wait(timeout: .now() + buildTimeout) == .success
    }

    /// One product through a node that asks for a file when it holds no demand and lets
    /// go of it when it does, reading the root of the folder the file would be in — so
    /// each change to its demand changes what it reads — and one product beside it.
    private func writeAProjectWithANodeThatFlipsItsDemand() throws {
        try write("src/probe/kept.txt", "kept\n")
        try write("src/b.txt", "b\n")
        try write("src/semel.fmla", """
            product 'a.txt' = DemandFlipper(asks: <probe/asked.txt>, folder: ['probe': Folder(path: <probe>).contentRoot]).output
            product 'b.txt' = StaticFile(path: <b.txt>).output
            """)
    }

    func test_aBuildOverANodeWhoseDemandsAlternateEndsAndNamesTheNodeAndItsDemand() throws {
        try writeAProjectWithANodeThatFlipsItsDemand()
        let destination = makeTempDirectory()
        let lines = Locked<[String]>(wrappedValue: [])
        interpreter.output = { line in lines.wrappedValue += [line] }

        guard finishes("build src --into \(destination.path)") else {
            return XCTFail("the build did not end in \(buildTimeout) s:\n\(lines.wrappedValue.joined(separator: "\n"))")
        }

        let printed    = lines.wrappedValue
        let transcript = printed.joined(separator: "\n")
        let headline   = "DemandFlipper does not settle: what it asks for changes what it reads, "
                       + "and what it reads changes what it asks for"
        guard let block = printed.firstIndex(of: headline) else {
            return XCTFail("the report names the node\n\(transcript)")
        }
        XCTAssertEqual(printed[block - 1], "a.txt:", transcript)
        XCTAssertEqual(Array(printed[(block + 1)...].prefix(2)),
                       ["  asks for and lets go of: src/probe/asked.txt",
                        "  stopped at: \(ConvergenceWatch.repeatLimit) times over the same inputs"], transcript)
        XCTAssertGreaterThan(interpreter.errorsReported, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.appendingPathComponent("b.txt").path),
                      "what the node does not reach is built\n\(transcript)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("a.txt").path), transcript)
    }

    /// The stop lasts until the graph is changed from outside, and no longer: a push that
    /// takes the node's reason to alternate away is a build that ends clean.
    func test_aNodeStoppedForNotSettlingRunsAgainOnceAPushLetsItSettle() throws {
        try writeAProjectWithANodeThatFlipsItsDemand()
        guard finishes("build src") else {
            return XCTFail("precondition: the first build ends")
        }
        XCTAssertGreaterThan(interpreter.errorsReported, 0, "precondition: the first build names the node")

        try write("src/probe/settle.txt", "settle\n")
        let destination = makeTempDirectory()
        var lines: [String] = []
        interpreter.output = { lines.append($0) }
        interpreter.handleCommand("build src --into \(destination.path)")

        let transcript = lines.joined(separator: "\n")
        XCTAssertFalse(transcript.contains("does not settle"), transcript)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("a.txt"), encoding: .utf8), "settled", transcript)
    }
}

/// A node whose demand alternates with what it causes, until its folder holds
/// `settle.txt`: with no wire on `asked` it asks for the file its `asks` names, and with
/// one it lets go of it. The file is one nobody pushed, so asking makes it a name in the
/// folder and letting go takes the name out again, and the folder's root — which the node
/// reads — moves each time.
private struct DemandFlipper: Node {
    static let kind: UInt = 987_150

    static let asksProperty = "asks"
    static let folder       = "folder"
    static let asked        = "asked"
    static let output       = "output"

    var thisNode: NodeRecord

    init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    static let descriptor = NodeDescriptor(inputPorts: [.required(folder), .dynamic(asked)],
                                           outputPorts: [output],
                                           cachesOutputs: false)

    func process(input: ProcessInput) throws -> ProcessOutput {
        let path = thisNode.properties[Self.asksProperty] ?? ""
        let root = try input.onlyWire(onRequiredPort: Self.folder).value.expectValue().resolveAsString()
        if root.contains("settle.txt") {
            return .init(outputValues: [Self.output: .value(try "settled".intern())], inputWireSpecs: [Self.asked: [:]])
        }
        let holdsADemand = !(try input.wires(on: Self.asked)).isEmpty
        return .init(outputValues: [Self.output: .value(try "flipped".intern())],
                     inputWireSpecs: [Self.asked: holdsADemand ? [:] : [path: .staticFile(at: path)]])
    }
}
