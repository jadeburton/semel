//
//  SourcesRead.swift
//  SemelCore
//
//  The pushed sources outside a folder that the projects in the folder read (B-110).
//  Design: docs/superpowers/specs/2026-12-06-semel-build-rereads-outside-sources-design.md.
//
//  `build <folder>` pushes the folder. What its formulas read from beside it — a machine
//  file, a config, a package — was pushed once, when a settle reported it missing, and is
//  the graph's from then on. This answers which those are, so that a client can compare
//  them with the disk. It is the graph's own statement: a source is here because a wire
//  leads from it, through nodes that read what they are wired to, to the builder of a
//  formula in the folder.
//

import Foundation
import SemelDatabaseModels
import SemelNodeKit

public enum SourcesRead {

    /// One source, by its path from the root of the input file system.
    public struct Source: Equatable, Comparable {
        public let path:     String
        public let isFolder: Bool

        public static func < (lhs: Source, rhs: Source) -> Bool {
            (lhs.path, lhs.isFolder ? 1 : 0) < (rhs.path, rhs.isFolder ? 1 : 0)
        }
    }

    /// The pushed files and folders outside `folder` that the builders of the formulas in
    /// `folder` reach upstream, in path order. `folder` is relative to the input file
    /// system's root; the root itself has nothing outside it.
    ///
    /// A folder the graph reads stands for everything below it: its manifest names what it
    /// holds, so a file added to it is a change the graph is to see, and the folder is what
    /// a client pushes. A file below such a folder is therefore left out. A folder that
    /// contains `folder` is left out too, and the files read singly from it are kept: a
    /// node listing the tree's root does not make a build of one project a push of the
    /// tree.
    ///
    /// A wire into a port its node only holds is not followed. The project finder holds
    /// every builder in the graph and reads none, and a walk through it would reach every
    /// project there is.
    public static func outside(folder: String, database: DatabaseLayer = .shared) throws -> [Source] {
        guard !folder.isEmpty else {
            return []
        }
        // Outside the snapshot: a name not yet recorded is recorded by asking for it.
        let projectFileSymbolID = ProjectBuilder.projectFileInputPort.asSymbolID()
        return try database.withReadSnapshot {
            let builderIDs = try builders(ofFormulasIn: folder, projectFileSymbolID: projectFileSymbolID, database: database)
            let read       = try sourcesReached(from: builderIDs, database: database)
            return outermost(read.filter { !isAt($0.path, orBelow: folder) }, around: folder)
        }
    }

    // MARK: - The walk

    /// The builders whose formula file is below `folder`. A builder's one static wire is
    /// named by its formula's path, which is how the finder made it.
    private static func builders(ofFormulasIn folder: String, projectFileSymbolID: ObjectID,
                                 database: DatabaseLayer) throws -> [ObjectID] {
        var builderIDs: [ObjectID] = []
        for builder in try database.node.select(kind: ProjectBuilder.kind) {
            guard let builderID = builder.id else {
                continue
            }
            let formulas = try database.wire.select(goingToNodeID: builderID, toSymbolID: projectFileSymbolID)
            let isInFolder = formulas.contains { formula in
                relativePath(ofInputPath: formula.name.resolveSymbol()).map { isAt($0, orBelow: folder) } == true
            }
            if isInFolder {
                builderIDs.append(builderID)
            }
        }
        return builderIDs
    }

    /// Every pushed file and pinned folder of the input file system upstream of `nodeIDs`.
    private static func sourcesReached(from nodeIDs: [ObjectID], database: DatabaseLayer) throws -> [Source] {
        var sources: [Source] = []
        var pending  = nodeIDs
        var visited  = Set(nodeIDs)

        while let nodeID = pending.popLast() {
            guard let nodeRecord = try database.node.find(nodeID: nodeID) else {
                continue
            }
            switch nodeRecord.kind {
            case StaticFile.kind, Folder.kind:
                if let source = try pushedSource(nodeRecord) {
                    sources.append(source)
                }
            default:
                for wire in try database.wire.select(goingToNodeID: nodeID)
                where !nodeRecord.holdsWithoutReading(portSymbolID: wire.toSymbolID) && visited.insert(wire.fromNodeID).inserted {
                    pending.append(wire.fromNodeID)
                }
            }
        }
        return sources
    }

    /// The node as a source a push put there: a file with its bytes, a folder pinned, in
    /// the input file system. A name the graph only asks for is not one — a settle reports
    /// it missing, and that is the follow's to push.
    private static func pushedSource(_ nodeRecord: NodeRecord) throws -> Source? {
        guard let path = nodeRecord.properties[StaticFile.pathProperty].flatMap(relativePath(ofInputPath:)), !path.isEmpty,
              let pinnable = try nodeRecord.makeNode() as? any Pinnable, try pinnable.isPinned else {
            return nil
        }
        return Source(path: path, isFolder: nodeRecord.kind == Folder.kind)
    }

    // MARK: - Paths

    /// `input:/a/b` as `a/b`; nil for a path in another file system.
    private static func relativePath(ofInputPath path: String) -> String? {
        let root = FileSystemName.input + "/"
        guard path.hasPrefix(root) else {
            return path == FileSystemName.input ? "" : nil
        }
        return String(path.dropFirst(root.count))
    }

    private static func isAt(_ path: String, orBelow folder: String) -> Bool {
        path == folder || path.hasPrefix(folder + "/")
    }

    /// The sources with every one below a read folder left out, and every folder that
    /// contains `folder` left out, in path order.
    private static func outermost(_ sources: [Source], around folder: String) -> [Source] {
        let folders = sources.filter { $0.isFolder && !isAt(folder, orBelow: $0.path) }.map(\.path)
        let kept = Set(sources.map(\.path)).subtracting([folder]).compactMap { path -> Source? in
            let isFolder = folders.contains(path)
            guard isFolder || sources.contains(where: { $0.path == path && !$0.isFolder }) else {
                return nil
            }
            guard !folders.contains(where: { $0 != path && isAt(path, orBelow: $0) }) else {
                return nil
            }
            return Source(path: path, isFolder: isFolder)
        }
        return kept.sorted()
    }
}
