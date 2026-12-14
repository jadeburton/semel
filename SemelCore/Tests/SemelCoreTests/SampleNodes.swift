//
//  SampleNodes.swift
//  semel_tests
//
//  Stand-in node types for tests whose subject is the engine, not any particular node.
//
//  CacheTests and TypeRegistryTests would otherwise reach for a real toolchain node, which
//  the engine's package cannot see and should not need to. Their subjects are the cache-key
//  algorithm and the type registry; neither has anything to do with C.
//

@testable import SemelCore
import Foundation
import SemelDatabaseModels
import SemelNodeKit

/// A node with the shape the cache cares about: a configuration port, a content port, and
/// somewhere to put a result. Processing it does no work worth the name — it interns a
/// fixed string — so a test that drives it is testing the engine around it.
public struct SampleTool: Node {
    public static let kind: UInt = 987_101

    static let configuration = "configuration"
    static let input         = "input"
    static let output        = "output"
    static let errorLog      = "errorLog"
    static let infoLog       = "infoLog"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .dynamic(input)],
        outputPorts: [output, errorLog, infoLog]
    )

    /// Interns a result, so a test that makes the object store unwritable has something
    /// for the write to fail on. Every declared port is written: a node that leaves one
    /// unwritten is warned about and left scheduled.
    ///
    /// Returns at once, which is the point for the cache's tests: whether a result is
    /// stored is the type's declaration, so a run this quick is cached like any other.
    public func process(input: ProcessInput) throws -> ProcessOutput {
        .init(outputValues: [Self.output:   .value(try "result".intern()),
                                    Self.errorLog: .value(try "".intern()),
                                    Self.infoLog:  .value(try "".intern())],
                     inputWireSpecs: [:])
    }

    /// What this tool claims to read from outside its inputs beyond its tool binary. Nil,
    /// as for most nodes, unless a test sets it — CacheTests uses it to pin how the hook
    /// reaches the key.
    static var cacheKeyMaterialForTests: String?

    /// A stand-in for a real tool node, which declares the binary behind the tool its
    /// configuration names. A test's own material takes the place of the whole thing, so
    /// what reaches the key stays exactly what that test put there.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        if let material = Self.cacheKeyMaterialForTests {
            return material
        }
        return try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
    }

    /// Which implementation of this node type a test is standing in for. A shipped node
    /// type declares a constant and bumps it by editing the source; a test needs two
    /// implementations of one type within a single run, which only a variable gives.
    static var implementationVersionForTests: Int = 1

    public static var implementationVersion: Int { implementationVersionForTests }
}

/// A node that insists on its input's value, the way a tool reads the files it compiles.
///
/// The insisting is the point: `expectValue()` throws when there is no value to be had, and
/// what the engine does with that throw — write the state, not a sentence — is what a test
/// of the states needs a node for.
public struct DemandingSampleTool: Node {
    public static let kind: UInt = 987_104

    static let input  = "input"
    static let output = "output"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(input)],
        outputPorts: [output]
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        var text = ""
        for (_, value) in (input.inputValues[Self.input] ?? [:]).sorted(by: { $0.key < $1.key }) {
            text += try value.expectValue().resolveAsString()
        }
        return .init(outputValues: [Self.output: .value(try text.intern())], inputWireSpecs: [:])
    }
}

/// `SampleTool`'s shape, declared not to cache: what a type whose work costs less than a
/// lookup looks like to the engine.
public struct UncachedSampleTool: Node {
    public static let kind: UInt = 987_105

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(SampleTool.configuration)],
        outputPorts: [SampleTool.output],
        cachesOutputs: false
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        .init(outputValues: [SampleTool.output: .value(try "result".intern())], inputWireSpecs: [:])
    }
}

/// A node whose output is its input with a label in front: as large as what it reads and
/// never the same object, which is what a test of the cache's size needs — an output equal
/// to its input would be held by the input file system and cost the cache nothing.
public struct LabellingSampleTool: Node {
    public static let kind: UInt = 987_106

    static let input  = "input"
    static let output = "output"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(input)],
        outputPorts: [output]
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let text = try input.onlyWire(onRequiredPort: Self.input).value.expectValue().resolveAsString()
        return .init(outputValues: [Self.output: .value(try ("labelled: " + text).intern())], inputWireSpecs: [:])
    }
}

/// A second type, for the tests that need two that must not share a cache key or a kind.
public struct OtherSampleTool: Node {
    public static let kind: UInt = 987_102

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(SampleTool.configuration)],
        outputPorts: [SampleTool.output]
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        .init(outputValues: [:], inputWireSpecs: [:])
    }
}

/// A node with no input ports at all — the shape a `StaticFile` or a `Folder` has.
///
/// Exists so the source/processing distinction can be tested without dragging in the file
/// system. `process` is unreachable in a working graph; it throws rather than trapping,
/// because enforcing the engine's invariants is not a node's job and a third-party node
/// should not be able to bring the process down.
public struct SampleSourceNode: Node {
    public static let kind: UInt = 987_103

    static let output = "output"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(inputPorts: [], outputPorts: [output])

    public func process(input: ProcessInput) throws -> ProcessOutput {
        throw NodeError.sourceCannotProcess(type: "\(Self.self)")
    }
}

/// A tool that is started before it reads its sources, as a compiler handed paths is: what
/// reaches `process` reaches the tool. The runner it is handed is the test's, so a test of
/// a removal can hold the engine to never starting one over a source that is not there
/// (B-149).
public struct CompilingSampleTool: Node {
    public static let kind: UInt = 987_107

    static let input  = "input"
    static let output = "output"

    /// The runner each run is handed; nil runs nothing. A test installs a recording one.
    static var runner: ToolRunner?

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(input, .many)],
        outputPorts: [output]
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let wires = try input.wires(on: Self.input).sorted { $0.key < $1.key }
        _ = try Self.runner?.execute(arguments:               wires.map(\.key),
                                     environment:             [:],
                                     inputFiles:              [],
                                     expectedOutputFileNames: [],
                                     expectedOutputFolders:   [],
                                     output:                  ToolOutput(logError: { _ in },
                                                                         logMessage: { _ in },
                                                                         write: { _, _ in }))
        var text = ""
        for wire in wires {
            text += try wire.value.expectValue().resolveAsString()
        }
        return .init(outputValues: [Self.output: .value(try text.intern())], inputWireSpecs: [:])
    }
}

/// A tool that carries state from one run to the next, as an incremental compiler does
/// (B-172): `state` counts the runs it was handed a state on, and `output` says what it was
/// handed and what it read. A run handed a state is not `reproducible`.
public struct StatefulSampleTool: Node {
    public static let kind: UInt = 987_108

    static let input  = "input"
    static let output = "output"
    static let state  = "state"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(input)],
        outputPorts: [output, state],
        carriedStatePort: state
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let read = try input.onlyWire(onRequiredPort: Self.input).value.expectValue().resolveAsString()
        var handed = 0
        if case .value(let hash)? = input.previousState {
            handed = Int(try hash.resolveAsString()) ?? 0
        }
        let carried = input.previousState.map { if case .value = $0 { return true } else { return false } } ?? false
        return .init(outputValues: [Self.output: .value(try "\(read) after \(handed)".intern()),
                                    Self.state:  .value(try String(handed + 1).intern())],
                     inputWireSpecs: [:],
                     reproducible: !carried)
    }
}

/// A node that demands, for each wire on its input, a `LabellingSampleTool` over whatever
/// feeds that wire — named by role (`ProcessInput.source(ofWire:onPort:)`), never spelled
/// out — and publishes what the labellers made once they are wired to it (#276). It holds
/// the values of its input and nothing of where they came from, as a compile holds the
/// trees it was handed.
public struct SourceFollowingSampleTool: Node {
    public static let kind: UInt = 987_145

    static let input    = "input"
    static let labelled = "labelled"
    static let output   = "output"
    /// The wire each labeller reads its source on: one name whatever the demander calls
    /// its own wire, so two demanders over one source demand one labeller.
    static let labellerWire = "source"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(input, .many), .dynamic(labelled)],
        outputPorts: [output]
    )

    public func process(input: ProcessInput) throws -> ProcessOutput {
        var demands: [String: GraphSpecNode] = [:]
        for wireName in try input.wires(on: Self.input).keys {
            demands[wireName] = GraphSpecNode(LabellingSampleTool.self, inputs: [
                LabellingSampleTool.input: [Self.labellerWire: input.source(ofWire: wireName, onPort: Self.input)],
            ]).port(LabellingSampleTool.output)
        }
        var lines: [String] = []
        for (wireName, value) in try input.wires(on: Self.labelled).sorted(by: { $0.key < $1.key }) {
            lines.append("\(wireName): \(try value.expectValue().resolveAsString())")
        }
        return .init(outputValues: [Self.output: .value(try lines.joined(separator: "\n").intern())],
                     inputWireSpecs: [Self.labelled: demands])
    }
}
