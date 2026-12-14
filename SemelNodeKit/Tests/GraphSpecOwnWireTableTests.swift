//
//  GraphSpecOwnWireTableTests.swift
//  SemelNodeKitTests
//
//  #276, milestone 0. A demand naming the source of the demander's own wire folds into a
//  table that keeps the leaf by role — what a cache entry stores — and resolves, for one
//  demander, into the table the fully spelled demand would have folded into: every row
//  above the leaf under the identity its node has with that source.
//

@testable import SemelNodeKit
import XCTest

// MARK: - Stand-in node types

/// Kinds and nothing else, as `GraphSpecTableTests`' are: a fold never makes a node.
private struct OwnWireSource: WithKind {
    static let kind: UInt = 987_305
}

private struct OwnWireLabeller: WithKind {
    static let kind: UInt = 987_306
}

private struct OwnWireBuilder: WithKind {
    static let kind: UInt = 987_307
}

final class GraphSpecOwnWireTableTests: XCTestCase {

    override func setUpWithError() throws {
        try super.setUpWithError()
        try TypeRegistry.register(types: [OwnWireSource.self, OwnWireLabeller.self, OwnWireBuilder.self])
    }

    // MARK: - Trees

    private let demandedPort = "demanded"
    private let staticPort   = "trees"
    private let staticWire   = "P"

    private func leaf(wire: String? = nil, port: String? = nil) -> GraphSpecNode {
        ProcessInput(inputValues: [:]).source(ofWire: wire ?? staticWire, onPort: port ?? staticPort)
    }

    /// What feeds the demander's wire, spelled out: the tree the leaf stands for.
    private func spelledSource() -> GraphSpecNode {
        GraphSpecNode(OwnWireSource.self, properties: ["path": "input:/modules/P"]).port("tree")
    }

    /// A builder over a labeller over `source`, beside a labeller over a source of its own:
    /// two rows above the source, and one row that has nothing to do with it.
    private func demands(over source: GraphSpecNode) -> [String: [String: GraphSpecNode]] {
        let labelled = GraphSpecNode(OwnWireLabeller.self, inputs: ["input": ["source": source]]).port("labelled")
        let other    = GraphSpecNode(OwnWireLabeller.self, inputs: ["input": [
            "source": GraphSpecNode(OwnWireSource.self, properties: ["path": "input:/other"]).port("tree"),
        ]]).port("labelled")
        return [demandedPort: [
            "built": GraphSpecNode(OwnWireBuilder.self, properties: ["name": "A"],
                                   inputs: ["input": ["labelled": labelled]]).port("built"),
            "other": other,
        ]]
    }

    /// The reference the engine hands back for the demander's wire: the spelled source's
    /// identity, read at its port.
    private func sourceReference() throws -> GraphSpecTable.Reference {
        GraphSpecTable.Reference(identity: try spelledSource().identity(), outputPort: "tree")
    }

    // MARK: - Folding

    func test_aLeafIsFiledByRoleAndTheTreesComeBackWithIt() throws {
        let trees = demands(over: leaf())
        let table = try GraphSpecTable(trees: trees)

        XCTAssertEqual(Array(table.ownWires.values), [GraphSpecOwnWire(port: staticPort, wire: staticWire)])
        XCTAssertTrue(table.referencesOnlyHeldRows(), "a leaf is a row of its own kind, held as rows are")
        XCTAssertEqual(try table.trees(), trees)
    }

    /// The row above a leaf is filed under a key of the table's own: no node carries it,
    /// so nothing in the graph is found by it before the leaf is resolved.
    func test_aRowAboveALeafIsFiledUnderNoNodesIdentity() throws {
        let withLeaf = try GraphSpecTable(trees: demands(over: leaf()))
        let spelled  = try GraphSpecTable(trees: demands(over: spelledSource()))

        let builtWithLeaf = try XCTUnwrap(withLeaf.inputWireSpecs[demandedPort]?["built"])
        let builtSpelled  = try XCTUnwrap(spelled.inputWireSpecs[demandedPort]?["built"])
        XCTAssertNotEqual(builtWithLeaf.identity, builtSpelled.identity)
        XCTAssertEqual(withLeaf.inputWireSpecs[demandedPort]?["other"], spelled.inputWireSpecs[demandedPort]?["other"],
                       "a demand reaching no leaf is filed as it always was")
    }

    /// Stored by role: the leaf is written into the entry's bytes and read back, and a
    /// table with none is written as it always was, without the field.
    func test_aTableKeepsItsLeavesThroughItsEncoding() throws {
        let withLeaf = try GraphSpecTable(trees: demands(over: leaf()))
        let spelled  = try GraphSpecTable(trees: demands(over: spelledSource()))

        XCTAssertEqual(try GraphSpecTable.fromJSON(try withLeaf.toJSON()), withLeaf)
        XCTAssertTrue(try withLeaf.toJSON().contains("\"ownWires\""))
        XCTAssertFalse(try spelled.toJSON().contains("ownWires"))
    }

    func test_aTreeWithALeafDoesNotFoldOnItsOwn() {
        let tree = GraphSpecNode(OwnWireLabeller.self, inputs: ["input": ["source": leaf()]]).port("labelled")

        XCTAssertThrowsError(try GraphSpecTable.folding(tree: tree)) { error in
            guard case GraphSpecTableError.ownWireSourceWithoutDemander = error else {
                return XCTFail("got \(error)")
            }
        }
    }

    // MARK: - Resolving

    /// The resolved table is the spelled one, less the source's own rows: the source is a
    /// node the demander's wire already comes from, and the applier is handed it.
    func test_resolvingGivesTheTableTheSpelledDemandFoldsInto() throws {
        let spelled  = try GraphSpecTable(trees: demands(over: spelledSource()))
        let resolved = try GraphSpecTable(trees: demands(over: leaf())).resolvingOwnWires { _, _ in try sourceReference() }

        XCTAssertEqual(resolved.inputWireSpecs, spelled.inputWireSpecs)
        XCTAssertTrue(resolved.ownWires.isEmpty)
        for (identity, row) in resolved.rows {
            XCTAssertEqual(spelled.rows[identity], row, "the row filed under \(NodeIdentity.shown(identity))")
            XCTAssertEqual(try resolved.identity(of: row), identity, "each row under the identity its node has")
        }
        XCTAssertEqual(Set(spelled.rows.keys).subtracting(resolved.rows.keys), [try spelledSource().identity()])
    }

    /// A leaf placed as a demand of its own is the source itself, read at the wire's port.
    func test_aLeafDemandedOnItsOwnResolvesToTheSource() throws {
        let resolved = try GraphSpecTable(trees: [demandedPort: ["same": leaf()]]).resolvingOwnWires { _, _ in
            try sourceReference()
        }

        XCTAssertEqual(resolved.inputWireSpecs, [demandedPort: ["same": try sourceReference()]])
        XCTAssertTrue(resolved.rows.isEmpty)
    }

    /// The resolver is handed the names the demander wrote, once per leaf however many
    /// demands reach it, in the order of the names.
    func test_theResolverIsAskedOncePerLeafWithTheNamesWritten() throws {
        var trees = demands(over: leaf())
        trees[demandedPort]?["again"] = GraphSpecNode(OwnWireLabeller.self, properties: ["again": "yes"],
                                                      inputs: ["input": ["source": leaf()]]).port("labelled")
        trees[demandedPort]?["second"] = leaf(wire: "A", port: "headers")

        var asked: [String] = []
        _ = try GraphSpecTable(trees: trees).resolvingOwnWires { port, wire in
            asked.append("\(port) \(wire)")
            return try sourceReference()
        }

        XCTAssertEqual(asked, ["headers A", "\(staticPort) \(staticWire)"])
    }

    func test_whatTheResolverThrowsIsThrown() {
        struct NotWired: Error {}

        XCTAssertThrowsError(try GraphSpecTable(trees: demands(over: leaf())).resolvingOwnWires { _, _ in throw NotWired() }) {
            XCTAssertTrue($0 is NotWired, "got \($0)")
        }
    }

    func test_aTableWithoutLeavesIsAsItWas() throws {
        let spelled = try GraphSpecTable(trees: demands(over: spelledSource()))

        let resolved = try spelled.resolvingOwnWires { _, _ in
            XCTFail("nothing to resolve")
            return try sourceReference()
        }

        XCTAssertEqual(resolved, spelled)
    }
}
