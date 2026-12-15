// ClangModuleFiles.swift
// SemelClang
//
// The files one clang module reads out of one of its importer's trees (#276).

import Foundation
import SemelNodeKit
import SemelDatabaseModels

/// The files of one tree a module build reads, placed where the importer placed them.
///
/// `tree` is wired to the source of one of the importer's tree wires — its package
/// products' modules, its frameworks, a tree of its headers — by the milestone-0 leaf, and
/// `under` is where the importer laid that tree: `modules`, `frameworks`, or the wire's own
/// key for a header tree. `paths` names the files the module reads, by their paths in the
/// importer's sandbox, as a JSON list (as `TreeBuilder.links` is). What it publishes is the
/// subset at those paths, each at its path, and the links on the way to it: a path through a
/// link a framework keeps — `Headers` in a versioned framework — is the link and what it
/// names.
///
/// Without it a builder would be wired to a product's whole tree, and an edit to one module
/// of the product would rebuild every module of it; with it, a builder wakes only when a file
/// it reads changes. Not cached: picking entries out of a manifest costs less than a lookup,
/// as `TreeFile`'s does.
public struct ClangModuleFiles: Node {
    public static let kind: UInt = 64

    /// Where the importer laid the tree, relative to its sandbox; empty for its root.
    static let underProperty = "under"
    /// The files wanted, by their paths in the importer's sandbox, as a JSON list.
    static let pathsProperty = "paths"

    static let tree  = "tree"
    static let files = "files"

    /// The one wire on `tree`, whatever the importer called its own.
    static let treeWire = "tree"

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(tree)],
        outputPorts: [files],
        cachesOutputs: false
    )

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    /// The demand for the files at `paths` of the tree the importer laid under `under`,
    /// which `source` stands for. Read at `files`.
    static func spec(under: String, paths: [String], source: GraphSpecNode) throws -> GraphSpecNode {
        GraphSpecNode(ClangModuleFiles.self,
                      properties: [underProperty: under, pathsProperty: try paths.sorted().toJSON()],
                      inputs: [tree: [treeWire: source]]).port(files)
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let under = thisNode.properties[Self.underProperty] ?? ""
        let pathsText = thisNode.properties[Self.pathsProperty] ?? "[]"
        guard let paths = try? [String].fromJSON(pathsText) else {
            throw ErrorCondition.propertyNotOfForm(type: "ClangModuleFiles", property: Self.pathsProperty, form: .jsonStringList)
        }
        let treeValue = try input.onlyWire(onRequiredPort: Self.tree).value
        let manifest: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try treeValue.expectValue().resolveAsString())
        let subset: [TreeManifestEntry]
        do {
            subset = try manifest.entries(reaching: paths, under: under)
        } catch let error as TreeManifest.SubsetError {
            throw ClangModuleError(error)
        }
        return .init(outputValues: [Self.files: .value(try TreeManifest(entries: subset).toJSON().intern())],
                     inputWireSpecs: [:])
    }
}
