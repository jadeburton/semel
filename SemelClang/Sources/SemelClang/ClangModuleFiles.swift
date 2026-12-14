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
        let subset = try Self.entries(at: paths, of: manifest, under: under)
        return .init(outputValues: [Self.files: .value(try TreeManifest(entries: subset).toJSON().intern())],
                     inputWireSpecs: [:])
    }

    /// The entries of `manifest`, laid under `under`, that `paths` reach: each file, and
    /// each link a path passes through with what it names.
    static func entries(at paths: [String], of manifest: TreeManifest, under: String) throws -> [TreeManifestEntry] {
        let placed = manifest.entries.map { under.isEmpty ? $0 : $0.placed(under: Path(under)) }
        let byPath = Dictionary(placed.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var kept: [String: TreeManifestEntry] = [:]
        for wanted in paths {
            var path = wanted
            // A link names a path relative to its own folder, and may lead through another:
            // a bounded walk, so a cycle of links ends in an error rather than a hang.
            var steps = 0
            var reachedAFile = false
            resolving: while steps < Self.linkStepLimit {
                steps += 1
                if let entry = byPath[path] {
                    kept[path] = entry
                    guard let target = entry.symbolicLinkTarget else {
                        reachedAFile = true
                        break resolving
                    }
                    path = Self.resolved(target, from: Path(path).deletingLastComponent?.string ?? "")
                    continue resolving
                }
                let segments = Path(path).segments
                for count in stride(from: segments.count - 1, to: 0, by: -1) {
                    let prefix = segments.prefix(count).joined(separator: "/")
                    guard let link = byPath[prefix], let target = link.symbolicLinkTarget else {
                        continue
                    }
                    kept[prefix] = link
                    let rest = segments.dropFirst(count).joined(separator: "/")
                    let folder = Self.resolved(target, from: Path(prefix).deletingLastComponent?.string ?? "")
                    path = folder.isEmpty ? rest : folder + "/" + rest
                    continue resolving
                }
                throw ClangModuleError.fileNotInTree(path: wanted, under: under)
            }
            guard reachedAFile else {
                throw ClangModuleError.linksDoNotEnd(path: wanted, under: under, steps: Self.linkStepLimit)
            }
        }
        return kept.keys.sorted().compactMap { kept[$0] }
    }

    /// How many links one path may pass through: more is a cycle, or as good as one.
    static let linkStepLimit = 64

    /// `target`, a link's, from the link's folder `folder`, with `.` and `..` resolved.
    static func resolved(_ target: String, from folder: String) -> String {
        var segments = Path(folder).segments
        for segment in Path(target).segments {
            switch segment {
            case ".":
                continue
            case "..":
                _ = segments.popLast()
            default:
                segments.append(segment)
            }
        }
        return segments.joined(separator: "/")
    }
}
