//
//  OwnWireSourceTests.swift
//  SemelCoreTests
//
//  #276, milestone 0: a demand may name the source of the demander's own wire. On a real
//  processing loop, a `SourceFollowingSampleTool` demands a labeller over whatever feeds
//  its input wire, by role, and these hold the applier to the invariant: a node's output
//  is influenced by the graph's structure only through its inputs, everything it reads is
//  in its key, and a demand is stored by role — so a cached one replayed in another graph
//  resolves to that graph's sources.
//
//  Two graphs give the demander equal values from sources of different kinds and shapes:
//  graph A wires a pushed file to it, graph B a `DemandingSampleTool` reading another file
//  with the same bytes.
//

@testable import SemelCore
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class OwnWireSourceTests: SemelCoreTestCase {

    private var engine: BuildEngine!

    private let fileA = "input:/src/a.txt"
    private let fileB = "input:/src/b.txt"

    override func setUpWithError() throws {
        try super.setUpWithError()
        engine = try Self.startedEngine()
    }

    override func tearDown() {
        stopEngine()
        super.tearDown()
    }

    /// An engine over a database of its own, and so a cache of its own; the object store is
    /// the test's, shared.
    private static func startedEngine() throws -> BuildEngine {
        let engine = try BuildEngine(database: try DatabaseLayer(), startProcessingLoop: false)
        BuildEngine.shared = engine
        engine.startProcessingLoop()
        engine.waitUntilIdleBlocking()
        return engine
    }

    private func stopEngine() {
        engine?.stopProcessingLoop()
        engine?.waitUntilIdleBlocking()
        engine = nil
    }

    // MARK: - Graphs

    private func following(_ wires: [String: GraphSpecNode]) -> GraphSpecNode {
        GraphSpecNode(SourceFollowingSampleTool.self,
                      inputs: [SourceFollowingSampleTool.input: wires]).port(SourceFollowingSampleTool.output)
    }

    /// Graph A: the demander's wire comes from a pushed file.
    private func graphA(wire: String = "w") -> GraphSpecNode {
        following([wire: .staticFile(at: fileA)])
    }

    /// Graph B's source: a node of another kind, with an input of its own, reading another
    /// file. It publishes the file's bytes, so the demander is handed the value graph A
    /// hands it.
    private func sourceB() -> GraphSpecNode {
        GraphSpecNode(DemandingSampleTool.self,
                      inputs: [DemandingSampleTool.input: ["read": .staticFile(at: fileB)]]).port(DemandingSampleTool.output)
    }

    private func graphB() -> GraphSpecNode {
        following(["w": sourceB()])
    }

    /// The labeller a demand through the leaf stands for, spelled out over `source`.
    private func spelledLabeller(over source: GraphSpecNode) -> GraphSpecNode {
        GraphSpecNode(LabellingSampleTool.self,
                      inputs: [LabellingSampleTool.input: [SourceFollowingSampleTool.labellerWire: source]])
            .port(LabellingSampleTool.output)
    }

    // MARK: - Driving the loop

    private func push(_ contents: String, at path: String) async throws {
        engine.beginBatch()
        do {
            _ = try StaticFile.push(Array(contents.utf8), mode: FileMetadata.defaultMode, at: Path(path))
        } catch {
            engine.endBatch()
            throw error
        }
        engine.endBatch()
        await settle()
    }

    /// The node `specNode` describes, made in a batch of its own and settled.
    private func make(_ specNode: GraphSpecNode) async throws -> ObjectID {
        engine.beginBatch()
        let nodeID: ObjectID
        do {
            nodeID = try specNode.findOrCreateMatchingNode().fromNode.requireID()
        } catch {
            engine.endBatch()
            throw error
        }
        engine.endBatch()
        await settle()
        return nodeID
    }

    private func settle() async {
        engine.signalWorkAvailable()
        await engine.waitUntilIdle()
    }

    private var record: SettleRecord {
        get throws { try XCTUnwrap(engine.lastSettleRecord, "a settle that did work leaves a record") }
    }

    // MARK: - Reading the graph

    private func outputHash(_ nodeID: ObjectID) throws -> DataObjectHash {
        let value = try XCTUnwrap(try engine.database.node.find(nodeID: nodeID)).readFromOutputPort(SourceFollowingSampleTool.output)
        guard case .value(let hash) = value else {
            throw NoValue(description: "node #\(nodeID) has no value: \(String(describing: value))")
        }
        return hash
    }

    private struct NoValue: Error, CustomStringConvertible {
        let description: String
    }

    private func output(_ nodeID: ObjectID) throws -> String {
        try outputHash(nodeID).resolveAsString()
    }

    /// The key the node's inputs give it now: what a lookup for its next run would ask.
    private func cacheKey(_ nodeID: ObjectID) throws -> String? {
        let node = try XCTUnwrap(try engine.database.node.find(nodeID: nodeID)).makeNode()
        return try node.buildCacheKeyFromAllInputs(input: try node.buildProcessInput())
    }

    /// The labeller wired to the demander's dynamic port under `wire`, and the node the
    /// labeller's own input comes from.
    private func labeller(of demanderID: ObjectID, wire: String = "w") throws -> (labeller: ObjectID, source: ObjectID) {
        let labelled = try engine.database.wire.select(goingToNodeID: demanderID,
                                                       toSymbolID: SourceFollowingSampleTool.labelled.asSymbolID())
        let labelledWire = try XCTUnwrap(labelled.first { $0.name.resolveSymbol() == wire }, "the demand is wired")
        let sourceWires = try engine.database.wire.select(goingToNodeID: labelledWire.fromNodeID,
                                                          toSymbolID: LabellingSampleTool.input.asSymbolID())
        XCTAssertEqual(sourceWires.count, 1)
        let sourceWire = try XCTUnwrap(sourceWires.first)
        return (labelledWire.fromNodeID, sourceWire.fromNodeID)
    }

    /// The node in the graph carrying the identity `specNode` hashes to.
    private func node(describedBy specNode: GraphSpecNode) throws -> ObjectID {
        try XCTUnwrap(try engine.database.node.select(identity: try specNode.identity()).first,
                      "a node described by \(specNode.asString(omitOutputPort: false))").requireID()
    }

    private func labellerCount() throws -> Int {
        try engine.database.node.select(kind: LabellingSampleTool.kind).count
    }

    /// Both graphs built in one engine, A first: B's demander is then answered from what A's
    /// stored.
    private func buildBothGraphs() async throws -> (demanderA: ObjectID, demanderB: ObjectID) {
        try await push("hello", at: "src/a.txt")
        try await push("hello", at: "src/b.txt")
        let demanderA = try await make(graphA())
        let demanderB = try await make(graphB())
        return (demanderA, demanderB)
    }

    // MARK: - The leaf makes the node the spelled demand makes

    /// One identity: the labeller demanded through the leaf is the node a demand spelling
    /// out the file would have made, and applying that spelled demand finds it.
    func test_aDemandThroughTheLeafMakesTheNodeTheSpelledDemandMakes() async throws {
        try await push("hello", at: "src/a.txt")
        let demander = try await make(graphA())

        let demanded = try labeller(of: demander)
        XCTAssertEqual(demanded.source, try node(describedBy: .staticFile(at: fileA)), "wired from what feeds the demander's wire")
        XCTAssertEqual(demanded.labeller, try node(describedBy: spelledLabeller(over: .staticFile(at: fileA))))
        XCTAssertEqual(try spelledLabeller(over: .staticFile(at: fileA)).findOrCreateMatchingNode().fromNode.requireID(),
                       demanded.labeller)
        XCTAssertEqual(try labellerCount(), 1)
        XCTAssertEqual(try output(demander), "w: labelled: hello")
    }

    /// Two demanders wired to one source — under wires of different names — demand one node.
    func test_twoDemandersOnOneSourceDemandOneNode() async throws {
        try await push("hello", at: "src/a.txt")
        let first  = try await make(graphA(wire: "w"))
        let second = try await make(graphA(wire: "v"))

        XCTAssertNotEqual(first, second, "precondition: two demanders")
        XCTAssertEqual(try labeller(of: first, wire: "w").labeller, try labeller(of: second, wire: "v").labeller)
        XCTAssertEqual(try labellerCount(), 1)
    }

    // MARK: - Equal values, different sources

    /// The demanders see equal values from sources of different kinds and shapes: their
    /// outputs are the same bytes, their keys are the same keys, and the second is answered
    /// from the cache the first filled.
    func test_twoGraphsWithEqualValuesFromDifferentSourcesShareOutputsAndKeys() async throws {
        let (demanderA, demanderB) = try await buildBothGraphs()

        XCTAssertNotEqual(try labeller(of: demanderA).source, try labeller(of: demanderB).source,
                          "precondition: the wires come from different nodes")
        XCTAssertEqual(try record.outcomes[demanderB], .fromCache, "the second build is a cache hit")
        XCTAssertEqual(try outputHash(demanderA), try outputHash(demanderB))
        XCTAssertEqual(try output(demanderB), "w: labelled: hello")
        let keyA = try XCTUnwrap(try cacheKey(demanderA))
        XCTAssertEqual(keyA, try cacheKey(demanderB))
    }

    /// The entry graph B was answered from was written in graph A, whose demand named A's
    /// file. Replayed, it resolves to B's own source: B's labeller reads B's node, follows
    /// B's file and not A's, and B's output is what a cold run of B alone gives.
    func test_aReplayedDemandResolvesToTheReplayingGraphsSources() async throws {
        let (demanderA, demanderB) = try await buildBothGraphs()
        XCTAssertEqual(try record.outcomes[demanderB], .fromCache, "precondition: B replayed A's entry")

        XCTAssertEqual(try labeller(of: demanderB).source, try node(describedBy: sourceB()))
        XCTAssertEqual(try labeller(of: demanderA).source, try node(describedBy: .staticFile(at: fileA)))
        let replayed = try output(demanderB)

        try await push("changed", at: "src/b.txt")
        XCTAssertEqual(try output(demanderB), "w: labelled: changed", "B follows its own source")
        XCTAssertEqual(try output(demanderA), "w: labelled: hello")

        try await push("other", at: "src/a.txt")
        XCTAssertEqual(try output(demanderB), "w: labelled: changed", "and not A's")
        XCTAssertEqual(try output(demanderA), "w: labelled: other")

        // B alone, cold, in an engine of its own with nothing in its cache.
        stopEngine()
        engine = try Self.startedEngine()
        try await push("hello", at: "src/b.txt")
        let coldB = try await make(graphB())
        XCTAssertEqual(try record.outcomes[coldB], .computed, "precondition: a cold run")
        XCTAssertEqual(try output(coldB), replayed)
    }

    // MARK: - A leaf the demander cannot resolve

    /// A demand naming a wire the demander does not have, or a port that is not one of its
    /// static inputs, fails the demand with an error naming both.
    func test_aLeafNamingAWireTheDemanderLacksIsAnErrorNamingBoth() async throws {
        try await push("hello", at: "src/a.txt")
        let demanderID = try await make(graphA())
        let demander = try XCTUnwrap(try engine.database.node.find(nodeID: demanderID)).makeNode()
        let leaves = ProcessInput(inputValues: [:])

        for (port, wire) in [(SourceFollowingSampleTool.input, "missing"), (SourceFollowingSampleTool.labelled, "w"),
                             ("undeclared", "w")] {
            let output = ProcessOutput(outputValues: [SourceFollowingSampleTool.output: .value(try "".intern())],
                                       inputWireSpecs: [SourceFollowingSampleTool.labelled: [
                                           "w": spelledLabeller(over: leaves.source(ofWire: wire, onPort: port)),
                                       ]])
            engine.beginBatch()
            XCTAssertThrowsError(try demander.writeToOutputs(output: output)) { error in
                guard case GraphSpecApplierError.ownWireNotWired(let typeName, let portName, let wireName) = error else {
                    return XCTFail("got \(error)")
                }
                XCTAssertEqual(typeName, "SourceFollowingSampleTool")
                XCTAssertEqual(portName, port)
                XCTAssertEqual(wireName, wire)
                XCTAssertTrue("\(error)".contains("'\(port)'") && "\(error)".contains("'\(wire)'"), "\(error)")
            }
            engine.endBatch()
        }
    }

    /// A tree applied on its own has no demander to resolve a leaf against.
    func test_aTreeNamingAnOwnWireIsNotAppliedOnItsOwn() {
        let tree = spelledLabeller(over: ProcessInput(inputValues: [:]).source(ofWire: "w", onPort: "input"))

        XCTAssertThrowsError(try tree.findOrCreateMatchingNode()) { error in
            guard case GraphSpecTableError.ownWireSourceWithoutDemander = error else {
                return XCTFail("got \(error)")
            }
        }
    }
}
