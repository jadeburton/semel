//
//  TestCallWalker.swift
//  SemelSwift
//
//  Decides, for each test class, how far its tests are from being a function of their
//  inputs, by walking what they call through every module the test bundle links (B-172,
//  the test-nodes design, section 1). A function of the call graphs and the project's
//  list, so it is cached like a compile and runs again only when either changes. Its
//  verdicts say which classes may be a node; its report says why not, as a path a person
//  can act on, and what the list has yet to classify.
//

import Foundation
import SemelNodeKit
import SemelDatabaseModels

public struct TestCallWalker: Node {
    public static let kind: UInt = 55

    /// 2: a symbol of a walked module that no graph defines is skipped, not classified; a
    /// `usr:` pattern may end in `*`.
    /// 3: a call to a framework's Objective-C method reaches none of the project's overrides.
    /// 4: the shipped list (`TestCallList.shipped`) under the project's, which is optional; a
    /// call into the SDK that neither names is pure (the test-leaves design, step 4). The
    /// shipped list's text is part of this version: `TestCallListTests` pins its digest.
    public static let implementationVersion = 4

    // MARK: Ports

    /// One `SwiftCallGraph` for the test module and one for each module it links.
    static let callGraphs = "callGraphs"
    /// The project's list text, optional: lines it adds to the shipped list, and lines that
    /// replace the shipped list's for the same pattern.
    static let list = "list"
    /// A `TestClassVerdicts`, what the converter reads.
    static let verdicts = "verdicts"
    /// Text for people: a line for each class, then the list lines still to be written.
    static let report = "report"
    /// A `TestSelection` of the classes that may be a node, `pure` and `clock` (the owner,
    /// 2026-12-02: a clock reader is one while the shifted-clock runs agree): what the
    /// test runner runs.
    static let admitted = "admitted"

    /// The class every XCTest case inherits from, which no module in the graphs defines.
    static let testCaseUSR = "c:objc(cs)XCTestCase"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(callGraphs, .many), .optional(list)],
        outputPorts: [verdicts, report, admitted]
    )

    // MARK: Processing

    public func process(input: ProcessInput) throws -> ProcessOutput {
        // In the wires' name order: a dictionary yields its entries in an order seeded per
        // process, and which graph's definition of a USR is read must not depend on it.
        let graphWires = try input.wires(on: Self.callGraphs).sorted { $0.key < $1.key }
        let graphs = try graphWires.map { wire -> SwiftCallGraph in
            try TypeRegistry.decodeAndCast(encodedJSON: try wire.value.expectValue().resolveAsString())
        }
        let projectText = try input.onlyWire(onOptionalPort: Self.list).map { try $0.value.expectValue().resolveAsString() }
        let list = try TestCallList(shipped: TestCallList.shipped, project: projectText)

        let verdicts = TestCallWalk(graphs: graphs, list: list).verdicts()
        return .init(outputValues: [Self.verdicts: .value(try verdicts.toJSON().intern()),
                                    Self.report:   .value(try Self.report(of: verdicts).intern()),
                                    Self.admitted: .value(try Self.admitted(by: verdicts).toJSON().intern())],
                     inputWireSpecs: [:])
    }

    /// The classes whose tests may run as a node.
    static func admitted(by verdicts: TestClassVerdicts) -> TestSelection {
        let classes = verdicts.classes.filter { $0.verdict != .ambient }.map(\.testClass)
        return TestSelection(classes: classes, classesSeen: verdicts.classes.count)
    }

    /// A line for each class, then what the list lacks as lines to paste into it.
    static func report(of verdicts: TestClassVerdicts) -> String {
        var lines = verdicts.classes.map { entry -> String in
            let path = entry.path.isEmpty ? "" : ": " + entry.path.joined(separator: " → ")
            return "\(entry.testClass): \(entry.verdict.rawValue)\(path)"
        }
        if !verdicts.unclassified.isEmpty {
            lines.append("")
            lines.append("# In no list, nor the SDK's; each counts as ambient until the project's list classifies it.")
            lines += verdicts.unclassified.map { symbol in
                // A symbol the index gave no module can only be named by its USR.
                let pattern = symbol.module == nil ? "\(TestCallList.usrPrefix)\(symbol.usr)" : TestCallList.name(of: symbol)
                return "\(TestCallClass.ambient.rawValue) \(pattern)  # TODO"
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - The walk

/// The graphs indexed for walking, and the walk itself.
struct TestCallWalk {
    private let list: TestCallList
    /// The first definition of each USR, graphs in module order.
    private var definitionsByUSR: [String: SwiftCallGraph.Definition] = [:]
    /// Every definition that overrides or implements a USR, sorted by its own USR.
    private var implementationsByUSR: [String: [SwiftCallGraph.Definition]] = [:]
    private var definitionsByContainer: [String: [SwiftCallGraph.Definition]] = [:]
    private var externalsByUSR: [String: SwiftCallGraph.Symbol] = [:]
    /// The modules the graphs are of. A symbol of one that no graph defines has no body
    /// the index records: a stored property, an enum case, an initializer or conformance
    /// the compiler wrote. It reaches nothing, and is the project's own, not the list's.
    private var walkedModules: Set<String> = []
    /// The modules the SDK or the toolchain provides, by any graph's word: a call into one
    /// that no line names is pure, its leaves held (the test-leaves design).
    private var sdkModules: Set<String> = []
    /// The test classes by USR, with the module that defines them.
    private var testClasses: [String: (module: String, type: SwiftCallGraph.TypeDefinition)] = [:]

    init(graphs: [SwiftCallGraph], list: TestCallList) {
        self.list = list
        // Graphs in module order whatever order they arrived in, so a USR two graphs both
        // define resolves the same way every run.
        let ordered = graphs.sorted { $0.module < $1.module }
        walkedModules = Set(graphs.map(\.module))
        sdkModules = Set(graphs.flatMap(\.sdkModules))

        var typesByUSR: [String: (module: String, type: SwiftCallGraph.TypeDefinition)] = [:]
        for graph in ordered {
            for type in graph.types {
                if let earlier = typesByUSR[type.symbol.usr] {
                    // An extension names the type again, possibly with more bases.
                    let bases = Set(earlier.type.bases).union(type.bases).sorted()
                    typesByUSR[type.symbol.usr] = (earlier.module, .init(symbol: earlier.type.symbol, bases: bases))
                } else {
                    typesByUSR[type.symbol.usr] = (graph.module, type)
                }
            }
            for definition in graph.definitions {
                if definitionsByUSR[definition.symbol.usr] == nil {
                    definitionsByUSR[definition.symbol.usr] = definition
                }
                definition.overrides.forEach { implementationsByUSR[$0, default: []].append(definition) }
                definition.container.map { definitionsByContainer[$0, default: []].append(definition) }
            }
            for external in graph.externals where externalsByUSR[external.usr] == nil {
                externalsByUSR[external.usr] = external
            }
        }
        implementationsByUSR = implementationsByUSR.mapValues { $0.sorted { $0.symbol.usr < $1.symbol.usr } }
        definitionsByContainer = definitionsByContainer.mapValues { $0.sorted { $0.symbol.usr < $1.symbol.usr } }

        // The classes that reach XCTestCase, found by widening from it until nothing joins.
        var reaching: Set<String> = [TestCallWalker.testCaseUSR]
        var joined = true
        while joined {
            joined = false
            for (usr, entry) in typesByUSR where !reaching.contains(usr) && entry.type.bases.contains(where: reaching.contains) {
                reaching.insert(usr)
                joined = true
            }
        }
        testClasses = typesByUSR.filter { reaching.contains($0.key) }
    }

    func verdicts() -> TestClassVerdicts {
        var unclassified: [String: SwiftCallGraph.Symbol] = [:]
        let classes = testClasses.keys.sorted().map { usr -> TestClassVerdicts.ClassVerdict in
            let walked = walk(testClass: usr)
            walked.unclassified.forEach { unclassified[$0.usr] = $0 }
            return walked.verdict
        }
        return TestClassVerdicts(classes: classes, unclassified: Array(unclassified.values))
    }

    /// What a call to `usr` may reach through dynamic dispatch: every definition that
    /// overrides or implements it, except for a framework's Objective-C method. A call to
    /// one from the project is `super.setUp()` or a framework object's own method; taking
    /// every override would lead each test class's `super.setUpWithError()` into every
    /// other test class's. A framework calling back into an override is not a call the
    /// index records either way, and the overrides of a test class are walked from it.
    private func implementations(of usr: String) -> [SwiftCallGraph.Definition] {
        guard definitionsByUSR[usr] != nil || !usr.hasPrefix(Self.objectiveCUSRPrefix) else {
            return []
        }
        return implementationsByUSR[usr] ?? []
    }

    static let objectiveCUSRPrefix = "c:objc("

    /// Whether `symbol` is the SDK's: of a module a graph says the SDK or the toolchain
    /// provides, or, with no module, a C or Objective-C declaration — `c:@F@rand`,
    /// `c:objc(cs)NSProcessInfo…` — or one imported into Swift (`s:So…`). A project's own C
    /// code is held at its leaves the same way; one that reads what the conditions do not
    /// hold goes in its list.
    private func isTheSDKs(_ symbol: SwiftCallGraph.Symbol) -> Bool {
        guard let module = symbol.module else {
            return Self.importedUSRPrefixes.contains { symbol.usr.hasPrefix($0) }
        }
        return sdkModules.contains(module)
    }

    /// How a declaration from C or Objective-C starts its USR, as Clang names it or as Swift
    /// does once imported.
    static let importedUSRPrefixes = ["c:", "s:So", "s:SC"]

    /// The test class and every test class it inherits from, whose methods its tests include.
    private func hierarchy(of usr: String) -> Set<String> {
        var found: Set<String> = []
        var pending = [usr]
        while let next = pending.popLast() {
            guard testClasses[next] != nil, found.insert(next).inserted else {
                continue
            }
            pending += testClasses[next]?.type.bases ?? []
        }
        return found
    }

    /// Breadth-first, so the first external of the worst class that is found is at the
    /// shortest distance from a test method, and sorted wherever there is a choice, so the
    /// same graphs give the same path.
    private func walk(testClass usr: String) -> (verdict: TestClassVerdicts.ClassVerdict, unclassified: [SwiftCallGraph.Symbol]) {
        var queue = hierarchy(of: usr).sorted().flatMap { definitionsByContainer[$0] ?? [] }
        // Where each symbol was first reached from, by USR; a root has no entry.
        var parents: [String: String] = [:]
        var seen = Set(queue.map(\.symbol.usr))
        var reached: [(symbol: SwiftCallGraph.Symbol, callClass: TestCallClass)] = []
        var unclassified: [SwiftCallGraph.Symbol] = []
        var reachedExternals: Set<String> = []

        var next = 0
        while next < queue.count {
            let definition = queue[next]
            next += 1
            for callee in definition.calls {
                let targets = [definitionsByUSR[callee]].compactMap { $0 } + implementations(of: callee)
                for target in targets where seen.insert(target.symbol.usr).inserted {
                    parents[target.symbol.usr] = definition.symbol.usr
                    queue.append(target)
                }
                // A symbol some graph defines is walked into, not classified: the list is
                // for what the project's own modules do not contain.
                guard definitionsByUSR[callee] == nil, let external = externalsByUSR[callee],
                      external.module.map(walkedModules.contains) != true,
                      reachedExternals.insert(callee).inserted else {
                    continue
                }
                parents[callee] = definition.symbol.usr
                let callClass = list.classify(external) ?? (isTheSDKs(external) ? .pure : nil)
                if callClass == nil {
                    unclassified.append(external)
                }
                reached.append((external, callClass ?? .ambient))
            }
        }

        let worst = reached.map(\.callClass.severity).max() ?? 0
        let deciding = worst == 0 ? nil : reached.first { $0.callClass.severity == worst }
        let path = deciding.map { pathNames(to: $0.symbol, parents: parents) } ?? []
        let module = testClasses[usr]?.module ?? ""
        let name = testClasses[usr]?.type.symbol.qualifiedName ?? usr
        let verdict = TestClassVerdicts.ClassVerdict(testClass: "\(module).\(name)",
                                                    verdict: deciding?.callClass.verdict ?? .pure,
                                                    path: path)
        return (verdict, unclassified)
    }

    /// The qualified names from the root that reached `symbol` to `symbol`.
    private func pathNames(to symbol: SwiftCallGraph.Symbol, parents: [String: String]) -> [String] {
        var names = [symbol.qualifiedName]
        var current = symbol.usr
        while let parent = parents[current] {
            names.append(definitionsByUSR[parent]?.symbol.qualifiedName ?? parent)
            current = parent
        }
        return names.reversed()
    }
}
