//
//  BuildEngine+Versioning.swift
//  SemelCore
//
//  A cache key can prevent a wrong reuse; it cannot cause a recomputation. Nodes are
//  scheduled only on creation, on a wire change, on `nudge()` or after `reset`, so a new
//  Semel that computes different outputs from the same inputs would leave the old
//  artifacts published indefinitely, whatever the key says. The marker below has to
//  trigger, not merely compare.

import SemelDatabaseModels
import SemelNodeKit

/// The database was created by a Semel whose tables looked different. `reset` cannot help:
/// it preserves the input file system, and those rows live in the old tables. The only
/// safe move is a new database, which means pushing the sources again — with the old file
/// moved aside rather than deleted, which is what `reset` does with a graph it discards
/// and for the same reason: it is the evidence for whatever went wrong in it.
public struct DatabaseSchemaChangedError: UnrecoverableError {
    public let filePath: String

    public var unrecoverableDescription: String {
        """
        The database schema changed since \(filePath) was created.
        Move that file aside, with its `-wal` and `-shm` siblings, and push your sources again:

            mv "\(filePath)"* <another directory>/

        Those files are the only record of what that graph held, which is worth keeping if
        the schema is not the whole story.
        """
    }
}

extension BuildEngine {

    static let semelVersionKey = "semelVersion"

    /// Compares the database against the running Semel and reacts to a mismatch. Called
    /// once by `start()`, before the processing loop — not by the initialiser, which tests
    /// run over databases they prepared first and must not see wiped.
    ///
    /// - A schema mismatch throws `DatabaseSchemaChangedError`.
    /// - A version mismatch — a different recorded version, or none on a database that
    ///   already holds nodes — runs `reset()` and records the current version.
    /// - A fresh database is just stamped.
    func reconcileVersionMarkers() throws {
        guard try database.schemaFingerprint() == DatabaseLayer.expectedSchemaFingerprint() else {
            throw DatabaseSchemaChangedError(filePath: database.filePath ?? "(in-memory database)")
        }

        let recorded = try database.metadata.select(key: Self.semelVersionKey)
        guard recorded != Semel.version else {
            return
        }

        let isFresh = try recorded == nil && database.node.selectAll().isEmpty
        if !isFresh {
            Debug.log("Semel \(recorded ?? "of unknown version") built this graph; now \(Semel.version). Rebuilding.")
            // Without the cache, on one premise: a key carries the node type's
            // `implementationVersion`, so a type that changed what it emits for equal
            // inputs and *declared* a new version misses on its own key, while the types a
            // release left alone answer the rebuild from their entries rather than
            // building every project in the home cold. The premise is the author's, not
            // the mechanism's — AGENTS.md is where it is asked for — and a release where
            // nobody bumped republishes what the older code computed.
            let archivedGraphPath = try reset()
            try dropTheWiresIntoUndeclaredPorts()
            try restateThePortsOfPreservedNodes()
            // Before the fold, which reads it.
            try giveEveryPreservedFolderItsLinkPort()
            // After the restating, which changes what a source's port says and so what the
            // fold reads.
            try foldTheDerivedValuesOfEveryPreservedFolder()
            try giveEveryPreservedFileItsMode()
            // The one reset nobody asked for, so the one whose copy would otherwise appear
            // in the home unexplained. This runs from `BuildEngine.start(cacheLimit:)`, before a
            // server installs its reporter and before any client can be listening, so the
            // line goes to `noticeReporter`'s default and lands on the process's own
            // stdout — `semelserv`'s terminal. That default is the channel here, chosen
            // over `Debug.log`, which a release build compiles out.
            if let archivedGraphPath {
                Self.notice("Semel \(recorded ?? "of unknown version") built this graph; "
                          + "it was copied to \(archivedGraphPath), which is yours to delete.")
            }
        }
        try database.metadata.upsert(key: Self.semelVersionKey, value: Semel.version)
    }

    static let implementationVersionsKey = "implementationVersions"

    /// Every registered node type's kind and `implementationVersion`, one `kind=version`
    /// line each, by kind: what the graph's nodes were computed by.
    static func implementationVersionsText() -> String {
        TypeRegistry.registeredTypes.compactMap { $0 as? Node.Type }
            .map { ($0.kind, $0.implementationVersion) }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "\n")
    }

    /// Reschedules every node whose type's `implementationVersion` is not the one the graph
    /// recorded, after recording this Semel's. A version bump changes the key, and a key
    /// prevents a wrong reuse but schedules nothing: within one Semel release a node
    /// settled by the older code kept its output until `nudge` (B-172). Each such node's
    /// outputs are pending, so what reads them waits, and it runs again; what it then
    /// publishes reaches the nodes downstream as any change does. A graph that recorded no
    /// versions is stamped: what computed it is not known, and a release's `reset` already
    /// covers a release.
    func rescheduleNodesOfChangedTypes() throws {
        let current = Self.implementationVersionsText()
        let recorded = try database.metadata.select(key: Self.implementationVersionsKey)
        guard recorded != current else {
            return
        }
        if let recorded {
            var before: [UInt: String] = [:]
            for line in recorded.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                if parts.count == 2, let kind = UInt(parts[0]) {
                    before[kind] = parts[1]
                }
            }
            // A plain loop: a key path over the node metatypes stops SILGen (Swift 6.4.2).
            var changed = Set<UInt>()
            for registered in TypeRegistry.registeredTypes {
                guard let nodeType = registered as? Node.Type,
                      before[nodeType.kind] != String(nodeType.implementationVersion) else {
                    continue
                }
                changed.insert(nodeType.kind)
            }
            // A node with no inputs computes nothing, so has nothing to compute again.
            for nodeRecord in try database.node.selectAll() where changed.contains(nodeRecord.kind) {
                guard let node = try? nodeRecord.makeNode(), type(of: node).descriptor.hasInputs else {
                    continue
                }
                try nodeRecord.writePendingToAllOutputsOfNode()
                try nodeRecord.setScheduled(true)
            }
        }
        try database.metadata.upsert(key: Self.implementationVersionsKey, value: current)
    }

    /// Deletes every wire the rebuild preserved into a port its node's type no longer
    /// declares. `reset()` keeps `ProjectFinder` with its wires, and a release that gives
    /// the finder other ports — its two folder ports became one tree (B-135) — leaves the
    /// old ones' wires holding up the folders they come from, read by nothing, and
    /// `applySpecs` never visits a port the node does not name. The finder is scheduled by
    /// the reset and demands what it reads afresh.
    private func dropTheWiresIntoUndeclaredPorts() throws {
        for node in try database.node.selectAll() {
            guard let nodeID = node.id,
                  let type = try? TypeRegistry.type(kind: node.kind) as? Node.Type else {
                continue
            }
            let declared = Set(type.descriptor.inputPorts.map { $0.name.asSymbolID() })
            for wire in try database.wire.select(goingToNodeID: nodeID) where !declared.contains(wire.toSymbolID) {
                try wire.deleteWire(database: database)
            }
        }
    }

    /// The rebuild deletes what it can, but `reset()` preserves the input file system, the
    /// output root and `ProjectFinder` with their ports — and those ports were written by
    /// another Semel, which spelled some of this version's states as an error carrying a
    /// word. A port still holding one of those words is restated as the state that says the
    /// same thing. Every other error is left alone: what a node said about itself is still
    /// what it said.
    ///
    /// Reading the message is what a migration is for, and this is the only place allowed
    /// to: the words below are older encodings, data rather than vocabulary, and nothing
    /// outside this function may compare against them.
    ///
    /// One of them was written for two states at once, which is the defect the states
    /// replace: 0.1.3 wrote "Deleted" both for a source the user removed and for a folder
    /// nobody had ever pushed into, and only the port it sits on tells those apart.
    private func restateThePortsOfPreservedNodes() throws {
        let placeholderOfVersion0_1_2 = "initializing"
        let removedInVersion0_1_3     = "Deleted"
        let unpinnedInVersion0_1_3    = "Deleted/Nonexistent"

        for node in try database.node.selectAll() {
            guard let nodeID = node.id else {
                continue
            }
            for port in try database.outputPort.selectAll(nodeID: nodeID) where port.valueKind == .error {
                let restatedKind: OutputPort.ValueKind

                switch try? port.dataObjectHash?.resolveAsString() {
                case placeholderOfVersion0_1_2:
                    restatedKind = .initializing

                case unpinnedInVersion0_1_3:
                    restatedKind = .deleted

                case removedInVersion0_1_3:
                    // A folder wrote this from its creation, before anyone had pushed into
                    // it; anything else wrote it when what it held was taken away.
                    restatedKind = node.kind == Folder.kind
                                && port.nameSymbolID.resolveSymbol() == Folder.pinnedOutputPort
                                 ? .initializing
                                 : .deleted

                default:
                    continue
                }

                var restated = port
                restated.valueKind = restatedKind
                restated.dataObjectHash = nil
                try database.outputPort.insertOrUpdate(restated)
            }
        }
    }

    /// Folds the content root and the subtree manifest of every `Folder` the rebuild
    /// preserved.
    ///
    /// `Folder.contentRoot` (B-26) and `Folder.subtreeManifest` (B-135) are ports a release
    /// added to a type that already had stored nodes. A node is given one row per declared
    /// port when it is created and only its own deletion takes them away, so a folder
    /// preserved from before either holds none for it, and folding is what makes the row:
    /// `writeToOutputPort` inserts what is not there, so the row arrives carrying a real
    /// value and never an empty state that `check` would pass over. The subtree manifest
    /// reads a subfolder with no row as one that has published nothing, which the rounds
    /// below correct as they reach it, as they do a root.
    ///
    /// An absent row is worse than a gap in a report. `contentStates` reads a child folder
    /// without one as `notProduced`, so an ancestor folded before the row exists says that
    /// whole subtree is empty — and the only thing that would ever mark that subtree again
    /// is a push into it. A root that lies is what the fold refuses when it declines to
    /// reach a product, and it is refused here for the same reason: every folder is marked,
    /// and the marks are drained before the engine serves anything.
    ///
    /// Marking all of them at once means the flush's rounds can refold an ancestor once per
    /// level, so the first launch after the upgrade costs O(folders × depth) folds. Bounded,
    /// paid once, and the most expensive moment this release has.
    ///
    /// Folders only. A port added to a type whose nodes are never scheduled — `StaticFile`
    /// declares no inputs — has no such route, and giving it an empty row would suppress the
    /// one finding that says so. Whoever adds that port writes the pass that fills it.
    private func foldTheDerivedValuesOfEveryPreservedFolder() throws {
        for node in try database.node.selectAll() where node.kind == Folder.kind {
            guard let nodeID = node.id else {
                continue
            }
            try Folder.markContentRootDirty(nodeID: nodeID)
            try Folder.markSubtreeManifestDirty(nodeID: nodeID)
        }
        try Folder.flushDirtyManifests()
    }

    /// Gives every preserved `Folder` the `symbolicLink` row it would have had from its
    /// creation (B-77): not a link, which is what a folder pushed before links were pushed
    /// is until the next push says otherwise. The fold and the manifest read a folder with
    /// no row as no link, but `check` names the missing row as damage, and rightly.
    private func giveEveryPreservedFolderItsLinkPort() throws {
        let portSymbolID = Folder.symbolicLinkOutputPort.asSymbolID()
        for node in try database.node.selectAll() where node.kind == Folder.kind {
            guard let nodeID = node.id,
                  try database.outputPort.select(nodeID: nodeID, nameSymbolID: portSymbolID) == nil else {
                continue
            }
            try node.writeToOutputPort(Folder.symbolicLinkOutputPort, value: Folder.notASymbolicLink)
        }
    }

    /// Gives every preserved `StaticFile` the `fileMetadata` row it would have had from its
    /// creation (B-108): the default mode, which is what a file created now holds until it
    /// is pushed. The pushed mode was never stored, so the next push is what states it —
    /// and, the row then changing, wakes whatever reads it.
    private func giveEveryPreservedFileItsMode() throws {
        let portSymbolID = StaticFile.fileMetadataOutputPort.asSymbolID()
        for node in try database.node.selectAll() where node.kind == StaticFile.kind {
            guard let nodeID = node.id,
                  try database.outputPort.select(nodeID: nodeID, nameSymbolID: portSymbolID) == nil else {
                continue
            }
            try node.writeToOutputPort(StaticFile.fileMetadataOutputPort,
                                       value: try StaticFile.metadataValue(mode: FileMetadata.defaultMode))
        }
    }
}
