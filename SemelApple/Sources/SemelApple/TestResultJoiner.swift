//
//  TestResultJoiner.swift
//  SemelApple
//
//  A test target's one result from its classes' (B-172): each class runs in a
//  `TestBundleRunner` of its own (`TestClassLister`), and the target's `<Target>.result`
//  product, which callers read as before, is their lines joined.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

public struct TestResultJoiner: Node {
    public static let kind: UInt = 53

    /// The bundle the classes are of: what a target with no test class says it ran.
    static let bundleProperty = "bundle"
    /// One wire per class, named by the class: its run's result line.
    static let input = "input"
    /// Every class's line, in the order of the classes' names.
    static let result = "result"

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.optional(input, .many)],
        outputPorts: [result],
        // Joining a few lines costs less than a lookup.
        cachesOutputs: false
    )

    /// A failed class is that class's error, on its own wire: the engine hands it on, and
    /// this node does not run.
    public func process(input: ProcessInput) throws -> ProcessOutput {
        let lines = try input.wires(on: Self.input).sorted { $0.key < $1.key }.map { _, value in
            try value.expectValue().resolveAsString()
        }
        let bundle = thisNode.properties[Self.bundleProperty] ?? ""
        let joined = lines.isEmpty ? "\(bundle): no test classes.\n" : lines.joined()
        return .init(outputValues: [Self.result: .value(try joined.intern())], inputWireSpecs: [:])
    }
}
