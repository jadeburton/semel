// GraphSpecTable.swift
// SemelNodeKit
//
// A node's demanded wire specs with every distinct spec node written once (B-121).
//
// A `GraphSpecNode` is the whole tree above a wire, spelled out: a node reached by two
// paths appears twice, and in a product's demand the settings chain under every compile
// appears thousands of times. The table keeps one row per identity — the same identity the
// graph stores for the node (B-115), so a row's key is the node's `Node.identity` — and
// each row names the sources of its wires by identity and output port, as the graph's
// wires do. The demanded wires are references into the table. Folding and unfolding are
// pure: no database, only the type registry the identity needs for a kind. The engine's
// applier walks the rows by identity (`GraphSpecTableApplier`), so a table is how every
// demand reaches the graph, a fresh one as well as a cached one.

import Foundation

public struct GraphSpecTable: Equatable, Codable {

    /// Where a wire comes from: the node, by identity, and the output port it is read at.
    /// The port is nil only for a demanded tree that names none, which the applier refuses
    /// to wire; the source of a wire inside the table always names one, or it would have
    /// had no identity to be folded under.
    public struct Reference: Equatable, Hashable, Codable {
        public let identity:   String
        public let outputPort: String?

        public init(identity: String, outputPort: String?) {
            self.identity   = identity
            self.outputPort = outputPort
        }
    }

    /// One named wire of one of a row's static ports.
    public struct Wire: Equatable, Codable {
        public let name:   String
        public let source: Reference

        public init(name: String, source: Reference) {
            self.name   = name
            self.source = source
        }
    }

    /// One static input port of a row, with its wires in the order the tree listed them.
    public struct Port: Equatable, Codable {
        public let portName: String
        public let wires:    [Wire]

        public init(portName: String, wires: [Wire]) {
            self.portName = portName
            self.wires    = wires
        }
    }

    /// One distinct spec node: what its identity is taken of, with the type named rather
    /// than numbered. The name is what a reader of a stored entry has to check against
    /// what this Semel links (`namesOnlyRegisteredTypes`), and what unfolds back into a
    /// tree; the kind is only ever needed to hash.
    ///
    /// Properties, ports and wires keep the order of the first occurrence folded, which is
    /// the order a node created from the tree is wired in.
    public struct Row: Equatable, Codable {
        public let typeName:   String
        public let properties: [GraphSpecProperty]
        public let inputs:     [Port]

        public init(typeName: String, properties: [GraphSpecProperty], inputs: [Port]) {
            self.typeName   = typeName
            self.properties = properties
            self.inputs     = inputs
        }
    }

    /// What the table was folded from, as references: per input port, per wire name, the
    /// node the wire should come from and the port it is read at.
    public let inputWireSpecs: [String: [String: Reference]]
    /// Every distinct node the demands reach, by identity.
    public let rows: [String: Row]
    /// The row kind of its own (#276): every leaf the demands reach, each naming one of
    /// the demander's static wires, by `NodeIdentity.ownWireKey`. A reference to one names
    /// no output port, since the wire's own port is the one read. A row with such a leaf
    /// among its sources, at any depth, is filed under a key the graph does not carry; the
    /// applier resolves the table against the demander's wires before it walks the rows
    /// (`resolvingOwnWires`). Stored as it was folded, by role, so a cache entry replayed
    /// in another graph resolves to that graph's sources.
    let ownWires: [String: GraphSpecOwnWire]

    /// A table as it stands — what a decoder does, and what a test does to write an entry
    /// that no fold of this Semel's trees would produce.
    public init(inputWireSpecs: [String: [String: Reference]], rows: [String: Row]) {
        self.init(inputWireSpecs: inputWireSpecs, rows: rows, ownWires: [:])
    }

    init(inputWireSpecs: [String: [String: Reference]], rows: [String: Row], ownWires: [String: GraphSpecOwnWire]) {
        self.inputWireSpecs = inputWireSpecs
        self.rows           = rows
        self.ownWires       = ownWires
    }

    private enum CodingKeys: String, CodingKey {
        case inputWireSpecs, rows, ownWires
    }

    /// The leaves are written only when there are any, so a table without them — every
    /// table before #276, and still nearly all — is the bytes it always was, and the keys
    /// and entries that hold one stay as they are.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(inputWireSpecs: try container.decode([String: [String: Reference]].self, forKey: .inputWireSpecs),
                  rows:           try container.decode([String: Row].self, forKey: .rows),
                  ownWires:       try container.decodeIfPresent([String: GraphSpecOwnWire].self, forKey: .ownWires) ?? [:])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(inputWireSpecs, forKey: .inputWireSpecs)
        try container.encode(rows, forKey: .rows)
        if !ownWires.isEmpty {
            try container.encode(ownWires, forKey: .ownWires)
        }
    }
}

// MARK: - Folding

/// A table that cannot be unfolded — a damaged entry, since a fold writes neither shape.
public enum GraphSpecTableError: Error, CustomStringConvertible {
    case missingRow(identity: String)
    case cycle(identity: String)
    /// A tree applied on its own — a formula's product, a root — that names the source of
    /// a demander's own wire: there is no demander whose wires could say what that is.
    case ownWireSourceWithoutDemander

    public var description: String {
        switch self {
        case .missingRow(let identity):
            return "a stored spec table names the node \(NodeIdentity.shown(identity)) and holds no row for it"
        case .cycle(let identity):
            return "a stored spec table has the node \(NodeIdentity.shown(identity)) among its own sources"
        case .ownWireSourceWithoutDemander:
            return "a tree names the source of a demander's own wire, and is applied with no demander to resolve it against"
        }
    }
}

extension GraphSpecTable {

    /// Folds demanded trees into a table: each node hashed once per occurrence, children
    /// first, and written once per identity.
    ///
    /// Ports and wires are folded in sorted order, so which occurrence of an identity is
    /// "first" — and so the order its row keeps — is the same in every process. Two
    /// occurrences of one identity differ at most in the order they list properties, ports
    /// and wires, which the identity does not see; they are one node in the graph, created
    /// once, and the table keeps one of them.
    ///
    /// `outputs` is not folded. It is outside the identity and nothing matches or creates
    /// through it, so a table unfolds to trees whose `outputs` are empty.
    public init(trees: [String: [String: GraphSpecNode]]) throws {
        var folder = GraphSpecFolder()
        var references: [String: [String: Reference]] = [:]
        for (portName, wireTrees) in trees.sorted(by: { $0.key < $1.key }) {
            var portReferences: [String: Reference] = [:]
            for (wireName, specNode) in wireTrees.sorted(by: { $0.key < $1.key }) {
                portReferences[wireName] = Reference(identity: try folder.fold(specNode),
                                                     outputPort: specNode.outputPort)
            }
            references[portName] = portReferences
        }
        self.init(inputWireSpecs: references, rows: folder.rows, ownWires: folder.ownWires)
    }

    /// One tree folded on its own — a formula's product, a root the engine makes — as the
    /// rows it reaches and the reference to its root. The table demands nothing: there is
    /// no port for the tree to be wired to, only a node to find or create. Nor is there a
    /// demander, so a tree naming the source of a demander's own wire does not fold.
    public static func folding(tree specNode: GraphSpecNode) throws -> (table: GraphSpecTable, root: Reference) {
        var folder = GraphSpecFolder()
        let root = Reference(identity: try folder.fold(specNode), outputPort: specNode.outputPort)
        guard folder.ownWires.isEmpty else {
            throw GraphSpecTableError.ownWireSourceWithoutDemander
        }
        return (GraphSpecTable(inputWireSpecs: [:], rows: folder.rows), root)
    }

    /// Whether every row names a node type this Semel links — the question a reader of a
    /// stored table asks before acting on it, asked once per distinct node rather than
    /// once per occurrence.
    public func namesOnlyRegisteredTypes() -> Bool {
        rows.values.allSatisfy { (try? TypeRegistry.kind(forTypeName: $0.typeName)) != nil }
    }

    /// Whether every reference — each demand and each row's wires — names a row the table
    /// holds. A fold writes no other kind, so a table that fails this is damaged; asked
    /// with one lookup per reference and no hash, which is what lets a reader refuse a
    /// damaged table without unfolding it.
    public func referencesOnlyHeldRows() -> Bool {
        let held = { (identity: String) in rows[identity] != nil || ownWires[identity] != nil }
        let demands = inputWireSpecs.values.allSatisfy { references in
            references.values.allSatisfy { held($0.identity) }
        }
        return demands && rows.values.allSatisfy { row in
            row.inputs.allSatisfy { port in
                port.wires.allSatisfy { held($0.source.identity) }
            }
        }
    }
}

/// The fold's working state: the rows written so far, the leaves met, and the identity of
/// every subtree already folded.
private struct GraphSpecFolder {
    var rows: [String: GraphSpecTable.Row] = [:]
    var ownWires: [String: GraphSpecOwnWire] = [:]
    /// The identity of every subtree already folded (`GraphSpecSubtreeKey`), so a subtree
    /// met again is found without hashing all of it. A tree product's builder demands one
    /// wire per file of the tree, each over the whole expression behind it — a signed Mac
    /// bundle's is the app's entire graph, 369 times over for NetNewsWire (B-77), where
    /// folding each occurrence again had one pass fold for over half an hour.
    private var folded: [GraphSpecSubtreeKey: String] = [:]

    /// The identity of `specNode`, with its row and every row below it written. The same
    /// hash `GraphSpecNode.identity()` takes, reached by the same recursion, so the key a
    /// row is filed under is the identity the graph stores for the node.
    mutating func fold(_ specNode: GraphSpecNode) throws -> String {
        if let ownWire = specNode.ownWire {
            let key = NodeIdentity.ownWireKey(ownWire)
            ownWires[key] = ownWire
            return key
        }
        let key = GraphSpecSubtreeKey(node: specNode)
        if let identity = folded[key] {
            return identity
        }
        let identity = try foldAnew(specNode)
        folded[key] = identity
        return identity
    }

    private mutating func foldAnew(_ specNode: GraphSpecNode) throws -> String {
        guard let kind = try? TypeRegistry.kind(forTypeName: specNode.typeName) else {
            throw GraphSpecIdentityError.unknownTypeName(specNode.typeName)
        }
        var rowPorts: [GraphSpecTable.Port] = []
        for port in specNode.inputs {
            var rowWires: [GraphSpecTable.Wire] = []
            for wire in port.wires {
                // A leaf is read at the port its wire reads, which the applier learns
                // when it resolves it.
                guard !wire.node.isOwnWireSource else {
                    rowWires.append(GraphSpecTable.Wire(name: wire.name,
                                                        source: .init(identity: try fold(wire.node), outputPort: nil)))
                    continue
                }
                // Asked before the source is folded, so the error names the tree's own
                // node rather than whatever lies below it.
                guard let sourcePort = wire.node.outputPort else {
                    throw GraphSpecIdentityError.wireWithoutOutputPort(wire: wire.name, typeName: wire.node.typeName)
                }
                rowWires.append(GraphSpecTable.Wire(name: wire.name,
                                                    source: .init(identity: try fold(wire.node), outputPort: sourcePort)))
            }
            rowPorts.append(GraphSpecTable.Port(portName: port.portName, wires: rowWires))
        }
        let row = GraphSpecTable.Row(typeName: specNode.typeName, properties: specNode.properties, inputs: rowPorts)
        let identity = try row.identity(kind: kind, sourceTypeName: { rows[$0]?.typeName },
                                        isOwnWire: { ownWires[$0] != nil })
        if rows[identity] == nil {
            rows[identity] = row
        }
        return identity
    }
}

// MARK: - A row's own identity

extension GraphSpecTable {

    /// The row filed under `identity`: what the applier reads for a node it has to make.
    public func row(identity: String) throws -> Row {
        guard let row = rows[identity] else {
            throw GraphSpecTableError.missingRow(identity: identity)
        }
        return row
    }

    /// The identity `row` gives itself: its kind, its properties and, per port and wire,
    /// the identity and port of the source — the identity the row names, not one computed
    /// from the row below it. One level, as `NodeRecord.recomputedIdentity` is, so it costs
    /// one hash however deep the table is; a fold files a row under this, and the applier
    /// asks it of a row before making a node from it, because a stored table's keys are
    /// read as they stand.
    public func identity(of row: Row) throws -> String {
        guard let kind = try? TypeRegistry.kind(forTypeName: row.typeName) else {
            throw GraphSpecIdentityError.unknownTypeName(row.typeName)
        }
        return try row.identity(kind: kind, sourceTypeName: { rows[$0]?.typeName }, isOwnWire: { ownWires[$0] != nil })
    }
}

extension GraphSpecTable.Row {

    /// The hash itself, over a kind the caller has already looked up. A wire whose source
    /// names no port has nothing to hash, as in a tree; `sourceTypeName` names that source
    /// for the error, when the table holds it.
    ///
    /// A wire from a leaf (`isOwnWire`) names no port either, and is hashed with an empty
    /// one: the key it gives is a table's own, under the leaf's key, which no node in the
    /// graph carries, and the row is filed under its node's identity only once the applier
    /// has resolved the leaf (`resolvingOwnWires`).
    func identity(kind: UInt, sourceTypeName: (String) -> String?, isOwnWire: (String) -> Bool) throws -> String {
        let ports = try inputs.map { port in
            NodeIdentity.Port(name: port.portName, wires: try port.wires.map { wire in
                if wire.source.outputPort == nil, isOwnWire(wire.source.identity) {
                    return NodeIdentity.Wire(name: wire.name, sourceIdentity: wire.source.identity, sourcePort: "")
                }
                guard let sourcePort = wire.source.outputPort else {
                    throw GraphSpecIdentityError.wireWithoutOutputPort(
                        wire: wire.name,
                        typeName: sourceTypeName(wire.source.identity) ?? NodeIdentity.shown(wire.source.identity))
                }
                return NodeIdentity.Wire(name: wire.name, sourceIdentity: wire.source.identity, sourcePort: sourcePort)
            })
        }
        return NodeIdentity.hash(kind: kind, properties: properties.map { ($0.key, $0.value) }, ports: ports)
    }
}

// MARK: - Resolving the leaves

extension GraphSpecTable {

    /// The table the graph is to be given, for one demander: each leaf replaced by the
    /// source of the demander's wire it names, which `sourceOfWire` gives by identity and
    /// output port, and every row above a leaf filed again under the identity its node has
    /// with that source — the identity the fully spelled tree would have had, because a
    /// row's identity is taken over its sources' identities, one level (B-115). The table
    /// that comes back holds no leaf; its references to the demander's sources name nodes
    /// it holds no row for, which the applier is handed beside it.
    ///
    /// `sourceOfWire` is the engine's, and is handed each leaf's port and wire: the two
    /// names the demander wrote. It throws, naming both, when the demander has no such
    /// wire. A table with no leaf comes back as it is, without a call.
    ///
    /// Pure, like the fold: only the type registry, for the kind of a row hashed again. A
    /// row with no leaf below it keeps the key it was filed under.
    public func resolvingOwnWires(_ sourceOfWire: (_ port: String, _ wire: String) throws -> Reference) throws -> GraphSpecTable {
        guard !ownWires.isEmpty else {
            return self
        }
        var resolver = GraphSpecOwnWireResolver(table: self)
        // In the order of the names, so the leaf an error names is the same in every process.
        for (key, ownWire) in ownWires.sorted(by: { ($0.value.port, $0.value.wire) < ($1.value.port, $1.value.wire) }) {
            resolver.sources[key] = try sourceOfWire(ownWire.port, ownWire.wire)
        }
        var references: [String: [String: Reference]] = [:]
        for (portName, portReferences) in inputWireSpecs.sorted(by: { $0.key < $1.key }) {
            var resolvedReferences: [String: Reference] = [:]
            for (wireName, reference) in portReferences.sorted(by: { $0.key < $1.key }) {
                resolvedReferences[wireName] = try resolver.resolved(reference)
            }
            references[portName] = resolvedReferences
        }
        for key in rows.keys.sorted() {
            _ = try resolver.identity(ofRow: key)
        }
        return GraphSpecTable(inputWireSpecs: references, rows: resolver.rows)
    }
}

/// The resolution's working state: each leaf's source, and each row's identity once known.
private struct GraphSpecOwnWireResolver {
    let table: GraphSpecTable
    /// Per leaf key, the demander's source it stands for.
    var sources: [String: GraphSpecTable.Reference] = [:]
    /// Per key a row was filed under, the identity its node has.
    var identities: [String: String] = [:]
    /// The rows again, each under the identity its node has.
    var rows: [String: GraphSpecTable.Row] = [:]
    var resolving: Set<String> = []

    init(table: GraphSpecTable) {
        self.table = table
    }

    mutating func resolved(_ reference: GraphSpecTable.Reference) throws -> GraphSpecTable.Reference {
        if let source = sources[reference.identity] {
            return source
        }
        return GraphSpecTable.Reference(identity: try identity(ofRow: reference.identity), outputPort: reference.outputPort)
    }

    /// As deep as the demanded graph, as the fold was. A stored table is read as it stands,
    /// so a damaged one with a cycle is an error and not a stack overflow.
    mutating func identity(ofRow key: String) throws -> String {
        if let identity = identities[key] {
            return identity
        }
        let row = try table.row(identity: key)
        guard resolving.insert(key).inserted else {
            throw GraphSpecTableError.cycle(identity: key)
        }
        defer { resolving.remove(key) }
        var reachesLeaf = false
        let inputs = try row.inputs.map { port in
            GraphSpecTable.Port(portName: port.portName, wires: try port.wires.map { wire in
                let source = try resolved(wire.source)
                if source != wire.source {
                    reachesLeaf = true
                }
                return GraphSpecTable.Wire(name: wire.name, source: source)
            })
        }
        var identity = key
        var resolvedRow = row
        if reachesLeaf {
            resolvedRow = GraphSpecTable.Row(typeName: row.typeName, properties: row.properties, inputs: inputs)
            identity = try table.identity(of: resolvedRow)
        }
        if rows[identity] == nil {
            rows[identity] = resolvedRow
        }
        identities[key] = identity
        return identity
    }
}

// MARK: - Unfolding

extension GraphSpecTable {

    /// The demanded trees back, one per wire.
    ///
    /// The engine never asks for them: its applier walks the rows by identity and builds
    /// no tree. This is the reader's view of a table, and what shows that a fold loses
    /// nothing a tree said — the property that lets the applier read the table instead.
    ///
    /// Each distinct node is built once and shared by every tree that reaches it: a tree's
    /// arrays are copy-on-write, so the thousand occurrences of one settings chain are one
    /// value in memory, as they are one row on disk.
    public func trees() throws -> [String: [String: GraphSpecNode]] {
        var unfolder = GraphSpecUnfolder(rows: rows, ownWires: ownWires)
        var trees: [String: [String: GraphSpecNode]] = [:]
        for (portName, references) in inputWireSpecs.sorted(by: { $0.key < $1.key }) {
            var portTrees: [String: GraphSpecNode] = [:]
            for (wireName, reference) in references.sorted(by: { $0.key < $1.key }) {
                portTrees[wireName] = try unfolder.tree(for: reference)
            }
            trees[portName] = portTrees
        }
        return trees
    }
}

/// The unfold's working state: each identity's tree, in its node-identity form, once built.
private struct GraphSpecUnfolder {
    let rows: [String: GraphSpecTable.Row]
    let ownWires: [String: GraphSpecOwnWire]
    var built: [String: GraphSpecNode] = [:]
    var unfolding: Set<String> = []

    init(rows: [String: GraphSpecTable.Row], ownWires: [String: GraphSpecOwnWire]) {
        self.rows     = rows
        self.ownWires = ownWires
    }

    mutating func tree(for reference: GraphSpecTable.Reference) throws -> GraphSpecNode {
        if let ownWire = ownWires[reference.identity] {
            return GraphSpecNode(ownWire: ownWire)
        }
        let specNode = try tree(identity: reference.identity)
        return GraphSpecNode(typeName: specNode.typeName, properties: specNode.properties,
                             inputs: specNode.inputs, outputPort: reference.outputPort)
    }

    /// Recursion is as deep as the demanded graph, which is what folding it took too. A
    /// fold cannot write a cycle — a row's identity is a hash over its sources' identities,
    /// so one would need a hash that contains itself — but a stored table is read as it
    /// stands, keys unverified, and a damaged one must be a miss and not a stack overflow.
    private mutating func tree(identity: String) throws -> GraphSpecNode {
        if let specNode = built[identity] {
            return specNode
        }
        guard let row = rows[identity] else {
            throw GraphSpecTableError.missingRow(identity: identity)
        }
        guard unfolding.insert(identity).inserted else {
            throw GraphSpecTableError.cycle(identity: identity)
        }
        defer { unfolding.remove(identity) }
        let inputs = try row.inputs.map { port in
            GraphSpecInputPort(portName: port.portName, wires: try port.wires.map { wire in
                GraphSpecWire(name: wire.name, node: try tree(for: wire.source))
            })
        }
        let specNode = GraphSpecNode(typeName: row.typeName, properties: row.properties, inputs: inputs)
        built[identity] = specNode
        return specNode
    }
}
