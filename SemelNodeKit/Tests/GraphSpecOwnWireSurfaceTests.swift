//
//  GraphSpecOwnWireSurfaceTests.swift
//  SemelNodeKitTests
//
//  #276, milestone 0. A demand may name the source of the demander's own wire, and the
//  leaf that names it must let a node name a structural position without seeing one. This
//  file reads the leaf as a node does — through the module's public surface alone, with a
//  plain import — and checks that nothing it can reach says anything about the source,
//  and that the sources declare no public way in beyond placing the leaf in a spec.
//

import Foundation
import SemelNodeKit
import XCTest

/// A type the registry knows, for a tree to be hashed down to its leaf.
private struct OwnWireConsumer: WithKind {
    static let kind: UInt = 987_308
}

final class GraphSpecOwnWireSurfaceTests: XCTestCase {

    /// Names no other text in a leaf could contain by accident.
    private let portName = "portNameOfTheLeaf"
    private let wireName = "wireNameOfTheLeaf"

    /// What two graphs feeding the wire from different sources hand a node: the same
    /// wire, the same value or another, and nothing of where it came from — which is the
    /// point. The leaf must come out the same either way.
    private func leaves() -> (first: GraphSpecNode, second: GraphSpecNode) {
        let first  = ProcessInput(inputValues: [portName: [wireName: .value(String(repeating: "a", count: 64))]])
        let second = ProcessInput(inputValues: [portName: [wireName: .value(String(repeating: "b", count: 64)),
                                                           "another": .noValue(reason: .pending)]])
        return (first.source(ofWire: wireName, onPort: portName), second.source(ofWire: wireName, onPort: portName))
    }

    // MARK: - What a node can read

    /// The leaf is a function of the two names: whatever feeds the wire, and whatever the
    /// input holds, the node is handed one value.
    func test_aLeafIsTheSameValueWhateverFeedsTheWire() {
        let (first, second) = leaves()

        XCTAssertEqual(first, second)
        XCTAssertEqual(ProcessInput(inputValues: [:]).source(ofWire: wireName, onPort: portName), first,
                       "not even the input asked is read")
    }

    func test_aLeafsPublicFieldsAreBlank() {
        let leaf = leaves().first

        XCTAssertEqual(leaf.typeName, "")
        XCTAssertEqual(leaf.properties, [])
        XCTAssertEqual(leaf.inputs, [])
        XCTAssertEqual(leaf.outputs, [])
        XCTAssertNil(leaf.outputPort)
    }

    /// Equality tells a leaf only from another leaf, never from a tree: a node comparing
    /// its leaf with a guess at the source learns nothing.
    func test_aLeafEqualsNoTree() {
        let leaf = leaves().first

        XCTAssertNotEqual(leaf, GraphSpecNode(typeName: ""))
        XCTAssertNotEqual(leaf, GraphSpecNode(typeName: "StaticFile", properties: [GraphSpecProperty(key: "path", value: "input:/a")],
                                              outputPort: "output"))
    }

    /// Every leaf renders as one text, which the parser does not read back, and none of
    /// the text forms Swift gives a value holds the names.
    func test_aLeafHasNoTextOfItsOwn() {
        let leaf  = leaves().first
        let other = ProcessInput(inputValues: [:]).source(ofWire: "else", onPort: "elsewhere")

        XCTAssertEqual(leaf.asString(omitOutputPort: false), other.asString(omitOutputPort: false))
        XCTAssertEqual(leaf.asString(pretty: true, omitOutputPort: true), other.asString(omitOutputPort: false))
        XCTAssertThrowsError(try GraphSpecNode.parse(leaf.asString(omitOutputPort: false)))

        var dumped = ""
        dump(leaf, to: &dumped)
        for text in [String(describing: leaf), String(reflecting: leaf), dumped] {
            XCTAssertFalse(text.contains(portName), text)
            XCTAssertFalse(text.contains(wireName), text)
        }
    }

    /// No encoded form, alone or in a tree: what a demand is stored as is its table.
    func test_aLeafHasNoEncodedForm() {
        let leaf = leaves().first
        let tree = GraphSpecNode(typeName: "SampleTool", inputs: [GraphSpecInputPort(portName: "input", wires: [
            GraphSpecWire(name: "w", node: leaf),
        ])], outputPort: "output")

        XCTAssertThrowsError(try JSONEncoder().encode(leaf))
        XCTAssertThrowsError(try JSONEncoder().encode(tree))
    }

    /// No identity: the source's is what it stands for, and only the applier learns it.
    func test_aLeafHasNoIdentity() throws {
        try TypeRegistry.register(types: [OwnWireConsumer.self])
        let leaf = leaves().first
        let tree = GraphSpecNode(OwnWireConsumer.self, inputs: ["input": ["w": leaf]]).port("output")

        for specNode in [leaf, tree] {
            XCTAssertThrowsError(try specNode.identity()) { error in
                guard case GraphSpecIdentityError.ownWireSource = error else {
                    return XCTFail("got \(error)")
                }
            }
        }
    }

    // MARK: - What the sources declare

    private static let sourcesFolder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SemelNodeKit", isDirectory: true)

    /// The public declarations that touch the leaf, and why each may: placing it, and the
    /// engine's resolution of a table — which hands the resolver the two names the
    /// demander wrote and nothing of the graph.
    private static let publicDeclarationsAllowed: Set<String> = [
        "public func source(ofWire wire: String, onPort port: String) -> GraphSpecNode {",
        "public func resolvingOwnWires(_ sourceOfWire: (_ port: String, _ wire: String) throws -> Reference) throws -> GraphSpecTable {",
    ]

    /// The leaf's type and the field that holds it are internal, and the only public
    /// declarations that touch it are the two allowed above: a node can make a leaf and
    /// place it, and read nothing back.
    func test_theLeafsPublicSurfaceIsPlacementOnly() throws {
        let leafFile = try String(contentsOf: Self.sourcesFolder.appendingPathComponent("GraphSpecOwnWire.swift"), encoding: .utf8)
        let leafFilePublic = Self.declarations(in: leafFile).filter { $0.contains("public") }
        XCTAssertEqual(leafFilePublic, ["public func source(ofWire wire: String, onPort port: String) -> GraphSpecNode {"],
                       "the leaf's own file declares one public thing: the way to make a leaf")

        var touching: Set<String> = []
        let files = try FileManager.default.contentsOfDirectory(at: Self.sourcesFolder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for declaration in Self.declarations(in: text) where declaration.contains("public")
                && (declaration.contains("ownWire") || declaration.contains("OwnWire") || declaration.contains("source(ofWire")) {
                touching.insert(declaration)
            }
        }
        XCTAssertEqual(touching, Self.publicDeclarationsAllowed)

        let nodeFile = try String(contentsOf: Self.sourcesFolder.appendingPathComponent("GraphSpec.swift"), encoding: .utf8)
        XCTAssertTrue(Self.declarations(in: nodeFile).contains("let ownWire: GraphSpecOwnWire?"),
                      "the field holding a leaf's role is declared internal")
        XCTAssertTrue(Self.declarations(in: leafFile).contains {
            $0.hasPrefix("struct GraphSpecOwnWire:")
        }, "the role's type is declared internal")
    }

    /// Every line of code, trimmed, comments left out.
    private static func declarations(in text: String) -> [String] {
        text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("//") }
    }
}
