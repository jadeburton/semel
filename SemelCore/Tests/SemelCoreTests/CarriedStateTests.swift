//
//  CarriedStateTests.swift
//  SemelCore
//
//  B-172. A node type may carry state from one run to the next — an incremental compiler's
//  — on an output port the engine hands back as `previousState`. The state is a value in
//  the graph like any other, never a folder of the machine's, and a run that used it is not
//  stored under its key.
//

@testable import SemelCore
import SemelNodeKit
import XCTest

final class CarriedStateTests: SemelCoreTestCase {

    private var engine: BuildEngine!
    private let configPath = "input:/cfg/semel.config"

    override func setUpWithError() throws {
        try super.setUpWithError()
        engine = try BuildEngine(database: try DatabaseLayer(), startProcessingLoop: false)
        BuildEngine.shared = engine
        engine.startProcessingLoop()
        engine.waitUntilIdleBlocking()
    }

    override func tearDown() {
        engine.stopProcessingLoop()
        engine.waitUntilIdleBlocking()
        engine = nil
        super.tearDown()
    }

    private func push(_ contents: String) throws {
        _ = try engine.inputFileSystem.ensureEntirePathExistsAsFolders("cfg", pinned: true)
        let (node, _) = try GraphSpecNode.parse("StaticFile(path: '\(configPath)')").findOrCreateMatchingNode()
        let file = try XCTUnwrap(node.nodeAsAny() as? StaticFile)
        _ = try file.replaceContent(try contents.intern())
    }

    private func settle() async {
        engine.signalWorkAvailable()
        await engine.waitUntilIdle()
    }

    private func output(of tool: ObjectID) throws -> String {
        try engine.database.node.select(nodeID: tool).readFromOutputPort(StatefulSampleTool.output).expectValue().resolveAsString()
    }

    private func storedEntries() throws -> Int {
        try engine.database.cacheEntry.selectAllContent().count
    }

    /// The first run is handed nothing, and is cached; each run after is handed what the
    /// last published, and is not.
    func test_eachRunIsHandedWhatTheLastCarriedAndARunThatUsedItIsNotCached() async throws {
        engine.beginBatch()
        try push("one")
        let tool = try GraphSpecNode.parse("StatefulSampleTool(input: ['cfg': StaticFile(path: '\(configPath)').output]).output")
            .findOrCreateMatchingNode().fromNode.requireID()
        engine.endBatch()
        await settle()
        XCTAssertEqual(try output(of: tool), "one after 0")
        XCTAssertEqual(try storedEntries(), 1, "a run from no state is cached")

        try push("two")
        await settle()
        XCTAssertEqual(try output(of: tool), "two after 1")

        try push("three")
        await settle()
        XCTAssertEqual(try output(of: tool), "three after 2")
        XCTAssertEqual(try storedEntries(), 1, "a run that read its state is stored under no key")
    }

    /// A node made before its type carried state has no row for the port: it runs, from no
    /// state, where reading the port stopped it from ever running.
    func test_aNodeWithNoRowForItsStatePortRunsFromNoState() async throws {
        engine.beginBatch()
        try push("one")
        let tool = try GraphSpecNode.parse("StatefulSampleTool(input: ['cfg': StaticFile(path: '\(configPath)').output]).output")
            .findOrCreateMatchingNode().fromNode.requireID()
        _ = try engine.database.outputPort.delete(nodeID: tool, nameSymbolID: StatefulSampleTool.state.asSymbolID())
        engine.endBatch()
        await settle()

        XCTAssertEqual(try output(of: tool), "one after 0")
    }
}
