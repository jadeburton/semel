//
//  GraphSpec.swift
//  SemelNodeKit
//
//  Pure model, serialisation, topology comparison, and parser for graph specs.
//  No database or live-graph access — see GraphSpecApplier.swift for that.
//
//  String format
//  ─────────────
//  A node is serialised as:
//      TypeName(key: 'value', portName: ["wireName": ShapeNode, ...]).outputPort
//
//  Parameters inside the parentheses are a flat, ordered list.  Three kinds:
//    • Arg    — init-time quoted value    e.g.  path: 'src/hello.c'
//    • Input  — named-wire array         e.g.  input: ["hello.c": StaticFile(...).output]
//    • Output — output spec       e.g.  output -> ["result": StaticFile(...)]
//               (parsed and stored; not yet used in topology matching)
//
//  Each element inside an input/output array is a named wire entry:
//      "wireName": ShapeNode
//  Wire names correspond to Wire.name in the database and uniquely identify
//  each wire feeding a given port when multiple wires are present.
//
//  The trailing `.outputPort` suffix is optional:
//    • Present  → wire-endpoint form, used in spec strings
//    • Absent   → node-identity form, the tree a node's identity is the hash of
//
//
//  Examples:
//      StaticFile(path: 'src/hello.c').output
//      ClangPreprocessor(
//          configuration: ["config": SettingsLiteral(tool: 'preprocessor').output],
//          input: ["hello.c": StaticFile(path: 'hello.c').output]).output
//      ClangLinker(
//          objectFiles: ["compiler_hello": ClangCompiler(...).output,
//                        "compiler_main":  ClangCompiler(...).output]).output
//

import Foundation


// MARK: - Model

/// One init-time property that distinguishes a node from others of its type — `path` for a
/// StaticFile, `moduleName` for a compile.
///
/// Called a property, not an argument, because that is what a node calls it: these are
/// exactly a node's `properties`, rendered into a spec.
public struct GraphSpecProperty: Equatable, Hashable, Codable {
    public let key: String
    public let value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

/// A single named wire feeding an input port.
public struct GraphSpecWire: Equatable, Codable {
    public let name: String          // wire name, e.g. "src/hello.c"
    public let node: GraphSpecNode  // the upstream node

    public init(name: String, node: GraphSpecNode) {
        self.name = name
        self.node = node
    }
}

/// A wired input port.  `wires` holds all named wires feeding this port.
public struct GraphSpecInputPort: Equatable, Codable {
    public let portName: String
    public let wires:    [GraphSpecWire]

    public init(portName: String, wires: [GraphSpecWire]) {
        self.portName = portName
        self.wires = wires
    }
}

/// An expected output port entry (future use — parsed but not yet matched).
public struct GraphSpecOutputPort: Equatable, Codable {
    public let portName: String
    public let wires:    [GraphSpecWire]

    public init(portName: String, wires: [GraphSpecWire]) {
        self.portName = portName
        self.wires = wires
    }
}

/// A node in the graph-spec tree.
public struct GraphSpecNode: Equatable {
    /// Swift type name of the Node, e.g. `"StaticFile"`, `"ClangCompiler"`.
    public let typeName:   String
    /// Init-time key-value properties (e.g. `path: 'src/hello.c'`).  Ordered.
    public let properties: [GraphSpecProperty]
    /// Wired input ports.  Ordered.
    public let inputs:     [GraphSpecInputPort]
    /// Expected output ports (future use — stored but not yet matched).
    public let outputs:    [GraphSpecOutputPort]
    /// Output port consumed downstream, or `nil` for the node-identity form.
    public let outputPort: String?
    /// Set only on a leaf naming the source of the demander's own wire
    /// (`ProcessInput.source(ofWire:onPort:)`), whose public fields are all blank. Internal:
    /// nothing outside this module reads it, and the engine reaches it only through the
    /// table a demand folds into (`GraphSpecTable.resolvingOwnWires`).
    let ownWire: GraphSpecOwnWire?

    public init(typeName:   String,
         properties: [GraphSpecProperty]   = [],
         inputs:     [GraphSpecInputPort]  = [],
         outputs:    [GraphSpecOutputPort] = [],
         outputPort: String?                = nil) {
        self.typeName   = typeName
        self.properties = properties
        self.inputs     = inputs
        self.outputs    = outputs
        self.outputPort = outputPort
        self.ownWire    = nil
    }

    /// A leaf: blank but for the role it names.
    init(ownWire: GraphSpecOwnWire) {
        self.typeName   = ""
        self.properties = []
        self.inputs     = []
        self.outputs    = []
        self.outputPort = nil
        self.ownWire    = ownWire
    }

    /// Whether this is a leaf naming the source of the demander's own wire.
    var isOwnWireSource: Bool {
        ownWire != nil
    }
}

// MARK: - Coding

/// A tree that cannot be encoded: one holding a leaf (`ProcessInput.source(ofWire:onPort:)`).
public enum GraphSpecEncodingError: Error, CustomStringConvertible {
    case ownWireSource

    public var description: String {
        switch self {
        case .ownWireSource:
            return "a spec naming the source of a demander's own wire has no encoded form; it is only placed in a demand"
        }
    }
}

/// Written out so that a leaf has no encoded form: what a demand is stored as is its
/// table (`GraphSpecTable`), never a tree, and a leaf encoded as a tree would be text a node
/// could read back. Every other tree encodes as its five fields, as it always has.
extension GraphSpecNode: Codable {

    private enum CodingKeys: String, CodingKey {
        case typeName, properties, inputs, outputs, outputPort
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(typeName:   try container.decode(String.self, forKey: .typeName),
                  properties: try container.decode([GraphSpecProperty].self, forKey: .properties),
                  inputs:     try container.decode([GraphSpecInputPort].self, forKey: .inputs),
                  outputs:    try container.decode([GraphSpecOutputPort].self, forKey: .outputs),
                  outputPort: try container.decodeIfPresent(String.self, forKey: .outputPort))
    }

    public func encode(to encoder: Encoder) throws {
        guard !isOwnWireSource else {
            throw GraphSpecEncodingError.ownWireSource
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(typeName, forKey: .typeName)
        try container.encode(properties, forKey: .properties)
        try container.encode(inputs, forKey: .inputs)
        try container.encode(outputs, forKey: .outputs)
        try container.encodeIfPresent(outputPort, forKey: .outputPort)
    }
}

extension GraphSpecNode {

    /// The same tree with `key: value` added to every node `include` admits, at any depth.
    /// A node that already carries `key` keeps its own value: what a formula states wins
    /// over what a builder would stamp. `outputs` is not walked, so a node reachable only
    /// through an output wire is not stamped — nothing matches against it yet.
    public func adding(property key: String, value: String, where include: @escaping (GraphSpecNode) -> Bool) -> GraphSpecNode {
        var rewriter = GraphSpecRewriter { specNode in
            specNode.addingToItself(property: key, value: value, where: include)
        }
        return rewriter.rewrite(self)
    }

    /// This node with `key: value` added when `include` admits it and it has no `key` of
    /// its own, its inputs as they are: one step of `adding(property:)`.
    public func addingToItself(property key: String, value: String, where include: (GraphSpecNode) -> Bool) -> GraphSpecNode {
        guard !isOwnWireSource, include(self), !properties.contains(where: { $0.key == key }) else {
            return self
        }
        return GraphSpecNode(typeName: typeName, properties: properties + [GraphSpecProperty(key: key, value: value)],
                             inputs: inputs, outputs: outputs, outputPort: outputPort)
    }
}

// MARK: - Rewriting every node

/// A rewrite of every node of a tree, sources before the node they feed, each distinct
/// subtree rewritten once and the result shared wherever the subtree recurs.
///
/// A demanded tree is a graph spelled out: a node reached by two paths is in it twice, and
/// in an app's product the settings chain under every compile is there thousands of times.
/// In memory that costs nothing, since the copies share their arrays' storage — but a walk
/// that rebuilds each node it meets gives each occurrence storage of its own, and the tree
/// it returns is the spelled-out size. A formula's builder filling Sequel Ace's products
/// that way allocated six gigabytes in one pass (B-155). Here a subtree met again is a
/// lookup, which `==` answers from the shared storage without descending, and its one
/// rewritten copy is what every occurrence gets: the result shares what the input shared.
///
/// `outputs` is not walked: nothing is matched or created through an output wire.
public struct GraphSpecRewriter {

    private let rewriteNode: (GraphSpecNode) -> GraphSpecNode
    private var rewritten: [GraphSpecSubtreeKey: GraphSpecNode] = [:]

    /// `eachNode` is given a node whose inputs are rewritten already and returns it
    /// rewritten. It must be a function of the node alone, since its answer for one
    /// occurrence is the answer for all of them.
    public init(eachNode: @escaping (GraphSpecNode) -> GraphSpecNode) {
        rewriteNode = eachNode
    }

    /// How many distinct subtrees have been rewritten so far: what a test reads to see
    /// that a recurring one was rewritten once.
    public var rewrittenCount: Int {
        rewritten.count
    }

    public mutating func rewrite(_ specNode: GraphSpecNode) -> GraphSpecNode {
        // A leaf is not a node: it has nothing to rewrite, and a copy rebuilt through the
        // public initialiser would lose the role it names.
        guard !specNode.isOwnWireSource else {
            return specNode
        }
        let key = GraphSpecSubtreeKey(node: specNode)
        if let done = rewritten[key] {
            return done
        }
        var inputs: [GraphSpecInputPort] = []
        inputs.reserveCapacity(specNode.inputs.count)
        for port in specNode.inputs {
            var wires: [GraphSpecWire] = []
            wires.reserveCapacity(port.wires.count)
            for wire in port.wires {
                wires.append(GraphSpecWire(name: wire.name, node: rewrite(wire.node)))
            }
            inputs.append(GraphSpecInputPort(portName: port.portName, wires: wires))
        }
        let result = rewriteNode(GraphSpecNode(typeName: specNode.typeName, properties: specNode.properties,
                                               inputs: inputs, outputs: specNode.outputs,
                                               outputPort: specNode.outputPort))
        rewritten[key] = result
        return result
    }
}

/// A subtree as a dictionary key: hashed by its own node alone and compared whole. Copies
/// of one subtree share their storage, which `==` on an array checks before its elements,
/// so meeting a copy again costs a lookup rather than a walk; an equal subtree in storage
/// of its own is compared, which costs less than walking it again would.
public struct GraphSpecSubtreeKey: Hashable {
    public let node: GraphSpecNode

    public init(node: GraphSpecNode) {
        self.node = node
    }

    public static func == (lhs: GraphSpecSubtreeKey, rhs: GraphSpecSubtreeKey) -> Bool {
        lhs.node == rhs.node
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(node.typeName)
        hasher.combine(node.outputPort)
        hasher.combine(node.properties)
        for port in node.inputs {
            hasher.combine(port.portName)
            for wire in port.wires {
                hasher.combine(wire.name)
            }
        }
    }
}

extension GraphSpecNode {

    /// Whether a stored tree names only node types this Semel links, at every depth — the
    /// question a reader of a stored tree has to ask before acting on it, since a cache
    /// entry outlives the Semel that wrote it.
    ///
    /// `outputs` is not walked, for the same reason `adding(property:)` does not: nothing
    /// is matched or created through an output wire.
    public func namesOnlyRegisteredTypes() -> Bool {
        guard !isOwnWireSource else {
            return true
        }
        guard (try? TypeRegistry.kind(forTypeName: typeName)) != nil else {
            return false
        }
        return inputs.allSatisfy { port in
            port.wires.allSatisfy { $0.node.namesOnlyRegisteredTypes() }
        }
    }
}

// MARK: - Serialisation

extension GraphSpecNode {

    /// Renders the node to a string.
    /// - Parameter pretty: When `true`, output is indented for human readability.
    ///   When `false` (default), output is compact and suitable for DB storage.
    public func asString(pretty: Bool = false, omitOutputPort: Bool) -> String {
        asString(pretty: pretty, depth: 0, omitOutputPort: omitOutputPort)
    }

    private func asString(pretty: Bool, depth: Int, omitOutputPort: Bool) -> String {
        guard !isOwnWireSource else {
            return GraphSpecOwnWire.shown
        }
        let suffix   = omitOutputPort ? "" : (outputPort.map { ".\($0)" } ?? "")
        let indent    = pretty ? String(repeating: "  ", count: depth + 1) : ""
        let closing   = pretty ? "\n\(String(repeating: "  ", count: depth))" : ""
        let separator = pretty ? ",\n\(indent)" : ", "

        var params: [String] = []

        // Properties: key: 'value' — always sorted so the string is deterministic
        // regardless of dictionary-iteration order or formula-file ordering.
        for property in properties.sorted(by: { $0.key < $1.key }) {
            params.append("\(property.key): '\(property.value)'")
        }

        // Inputs: portName: ["wireName": ShapeNode, ...]
        for input in inputs {
            let wireStrings = Self.render(wires: input.wires, pretty: pretty, depth: depth)
            let inner = pretty
                ? "\n\(indent)\(wireStrings.joined(separator: separator))\n\(String(repeating: "  ", count: depth))"
                : wireStrings.joined(separator: separator)
            params.append("\(input.portName): [\(inner)]")
        }

        // Outputs: portName -> ["wireName": ShapeNode, ...] (future use)
        for output in outputs {
            let wireStrings = Self.render(wires: output.wires, pretty: pretty, depth: depth)
            let inner = pretty
                ? "\n\(indent)\(wireStrings.joined(separator: separator))\n\(String(repeating: "  ", count: depth))"
                : wireStrings.joined(separator: separator)
            params.append("\(output.portName) -> [\(inner)]")
        }

        let joinedParams = params.isEmpty
            ? ""
            : pretty
                ? "\n\(indent)\(params.joined(separator: separator))\(closing)"
                : params.joined(separator: separator)

        return "\(typeName)(\(joinedParams))\(suffix)"
    }

    /// One `"name": Node` entry per wire, sorted by wire name and then by the node the wire
    /// comes from. The rendered string is a node's identity, so the order a caller listed
    /// its wires in — a formula's line order, a dictionary's iteration order — must not
    /// make one demand two nodes. The second key only orders wires the engine refuses to
    /// store side by side; it costs nothing and leaves no pair unordered.
    private static func render(wires: [GraphSpecWire], pretty: Bool, depth: Int) -> [String] {
        wires
            .map { wire in
                (name: wire.name,
                 text: "\"\(wire.name)\": \(wire.node.asString(pretty: pretty, depth: depth + 1, omitOutputPort: false))")
            }
            .sorted { ($0.name, $0.text) < ($1.name, $1.text) }
            .map(\.text)
    }
}

// MARK: - Parser

/// A spec string that could not be read back. Sentences rather than case names, because
/// the engine interns a thrown error's text onto the failing node's output ports.
public enum GraphSpecParseError: Error, CustomStringConvertible {
    case unexpectedCharacter(Character?, context: String)
    case unexpectedEndOfInput(context: String)
    case emptyIdentifier

    public var description: String {
        switch self {
        case .unexpectedCharacter(let character, let context):
            guard let character else {
                return "a graph spec ended early — \(context)"
            }
            return "unexpected '\(character)' in a graph spec — \(context)"
        case .unexpectedEndOfInput(let context):
            return "a graph spec ended early — \(context)"
        case .emptyIdentifier:
            return "a graph spec has an empty name where a type or a port belongs"
        }
    }
}

extension GraphSpecNode {

    /// Parses a string produced by `asString()` back into a `GraphSpecNode`.
    public static func parse(_ string: String) throws -> GraphSpecNode {
        var parser = GraphSpecParser(string)
        return try parser.parseNode()
    }
}

// MARK: - Recursive-descent parser

private struct GraphSpecParser {

    private let chars: [Character]
    private var position: Int = 0

    init(_ string: String) { self.chars = Array(string) }

    // ── Entry ─────────────────────────────────────────────────────────────────

    mutating func parseNode() throws -> GraphSpecNode {
        skipWhitespace()
        let typeName = try parseIdentifier()
        try consume("(")
        skipWhitespace()

        var properties: [GraphSpecProperty]   = []
        var inputs:     [GraphSpecInputPort]  = []
        var outputs:    [GraphSpecOutputPort] = []

        if peek() != ")" {
            try parseParamList(properties: &properties, inputs: &inputs, outputs: &outputs)
        }
        skipWhitespace()
        try consume(")")

        let outputPort = try parseOptionalOutputPort()
        return GraphSpecNode(typeName:   typeName,
                              properties: properties,
                              inputs:     inputs,
                              outputs:    outputs,
                              outputPort: outputPort)
    }

    // ── Parameter list ────────────────────────────────────────────────────────

    mutating func parseParamList(properties: inout [GraphSpecProperty],
                                 inputs:     inout [GraphSpecInputPort],
                                 outputs:    inout [GraphSpecOutputPort]) throws {
        try parseOneParam(properties: &properties, inputs: &inputs, outputs: &outputs)
        while peek() == "," {
            advance()
            skipWhitespace()
            guard peek() != ")" else { break }
            try parseOneParam(properties: &properties, inputs: &inputs, outputs: &outputs)
        }
    }

    /// Parse one parameter.  Operator and value type determine kind:
    ///
    ///   `key: 'value'`              → property (quoted string after `:`)
    ///   `key.dotted: 'value'`       → property (dotted key, e.g. toolDescriptor.name)
    ///   `key: [...]`                → input (wire array after `:`)
    ///   `key -> [...]`              → output (future use)
    mutating func parseOneParam(properties: inout [GraphSpecProperty],
                                inputs:     inout [GraphSpecInputPort],
                                outputs:    inout [GraphSpecOutputPort]) throws {
        skipWhitespace()
        let key = try parseDottedKey()
        skipWhitespace()

        if peek() == ":" {
            advance()
            skipWhitespace()
            if peek() == "[" {
                // input wire port:  key: [...]
                let wires = try parseWireArray()
                inputs.append(GraphSpecInputPort(portName: key, wires: wires))
            } else {
                // property:  key: 'value'
                let value = try parseQuotedString()
                properties.append(GraphSpecProperty(key: key, value: value))
            }

        } else if peek() == "-" {
            // output:  key -> [...]
            advance()           // consume '-'
            try consume(">")   // consume '>'
            skipWhitespace()
            let wires = try parseWireArray()
            outputs.append(GraphSpecOutputPort(portName: key, wires: wires))

        } else {
            throw GraphSpecParseError.unexpectedCharacter(
                peek(), context: "expected ':' or '->' after key '\(key)'. Parsing: \(String(chars))")
        }
    }

    // ── Wire array: [ entry, entry, ... ] ────────────────────────────────────

    mutating func parseWireArray() throws -> [GraphSpecWire] {
        try consume("[")
        skipWhitespace()
        var wires: [GraphSpecWire] = []
        if peek() != "]" {
            wires.append(try parseWireEntry())
            skipWhitespace()
            while peek() == "," {
                advance()
                skipWhitespace()
                wires.append(try parseWireEntry())
                skipWhitespace()
            }
        }
        try consume("]")
        return wires
    }

    // ── Wire entry: "name": ShapeNode ─────────────────────────────────────────

    mutating func parseWireEntry() throws -> GraphSpecWire {
        skipWhitespace()
        let wireName = try parseQuotedString()
        skipWhitespace()
        try consume(":")
        skipWhitespace()
        let node = try parseNode()
        return GraphSpecWire(name: wireName, node: node)
    }

    // ── Quoted string (single or double quotes) ───────────────────────────────

    mutating func parseQuotedString() throws -> String {
        guard let quote = peek(), quote == "'" || quote == "\"" else {
            throw GraphSpecParseError.unexpectedCharacter(
                peek(), context: "expected quoted string. Parsing: \(String(chars))")
        }
        advance()
        let value = try parseUntil(quote)
        advance()   // closing quote
        return value
    }

    // ── Optional trailing .outputPort ─────────────────────────────────────────

    mutating func parseOptionalOutputPort() throws -> String? {
        skipWhitespace()
        guard peek() == "." else {
            return nil
        }
        advance()
        return try parseIdentifier()
    }

    // ── Primitives ────────────────────────────────────────────────────────────

    mutating func parseIdentifier() throws -> String {
        skipWhitespace()
        var result = ""
        while let c = peek(), c.isLetter || c.isNumber || c == "_" {
            result.append(c); advance()
        }
        if result.isEmpty {
            throw GraphSpecParseError.emptyIdentifier
        }
        return result
    }

    /// Like `parseIdentifier()` but also consumes `.`-separated segments,
    /// producing a dotted key such as `toolDescriptor.name`.  Used only for
    /// parameter keys, where a `.` is a key separator rather than an output-port
    /// suffix.
    mutating func parseDottedKey() throws -> String {
        var key = try parseIdentifier()
        while peek() == "." {
            let savedPos = position
            advance()   // consume '.'
            if let c = peek(), c.isLetter || c == "_" {
                key += "." + (try parseIdentifier())
            } else {
                position = savedPos   // not a dotted key — leave '.' for caller
                break
            }
        }
        return key
    }

    mutating func parseUntil(_ stop: Character) throws -> String {
        var result = ""
        while let c = peek(), c != stop { result.append(c); advance() }
        return result
    }

    mutating func consume(_ expected: Character) throws {
        guard let c = peek() else {
            throw GraphSpecParseError.unexpectedEndOfInput(
                context: "expected '\(expected)'. Parsing: \(String(chars))")
        }
        guard c == expected else {
            throw GraphSpecParseError.unexpectedCharacter(
                c, context: "expected '\(expected)'. Parsing: \(String(chars))")
        }
        advance()
    }

    mutating func skipWhitespace() { while let c = peek(), c.isWhitespace { advance() } }
    func     peek()    -> Character? { position < chars.count ? chars[position] : nil }
    mutating func advance() { position += 1 }
}
