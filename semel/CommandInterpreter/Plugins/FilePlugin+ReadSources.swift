//
//  FilePlugin+ReadSources.swift
//  SemelCLI
//
//  What a build compares outside its folder (B-110): the sources its formulas read from
//  beside it, against the disk, with the push's own comparison.
//

import Foundation
import SemelNodeKit
import SemelProtocol

extension FilePlugin {

    /// Of `sources`, those the disk holds otherwise than the server does, in the order
    /// given: what a build of a folder pushes again from beside it.
    ///
    /// Compared as a push compares, and before one, so that a build can say what changed
    /// and say nothing of what did not. A file by its bytes and mode against the child its
    /// folder holds, all the files' folders asked in one request; a folder by its root,
    /// folded from the disk as a push folds it. A source the disk no longer has is not a
    /// change — a push only adds — and neither is one a build's export folder covers, nor
    /// one a `.semelignore` leaves out, which a push finds no more than a missing one.
    static func sourcesChangedOnDisk(_ sources: [ReadSource], context: any CommandContext) throws -> [ReadSource] {
        let exclusions = context.pushExclusions
        let isExcluded = { (path: Path) in
            exclusions.contains { path.string == $0 || path.string.hasPrefix($0 + "/") }
        }
        let lister = ExternalFileSystemLister(rootDirectoryPath: context.baseDirectory)
        let onDisk = sources.filter { source in
            var isDirectory: ObjCBool = false
            guard !isExcluded(Path(source.path)),
                  FileManager.default.fileExists(atPath: absolutePath(of: source.path, context: context),
                                                 isDirectory: &isDirectory),
                  isDirectory.boolValue == (source.kind == .folder) else {
                return false
            }
            // A `.semelignore` that does not read leaves the source in: its push says which line.
            let leftOut = (try? lister.leftOut(Path(source.path), isFolder: source.kind == .folder)) ?? nil
            return leftOut == nil
        }

        let files   = onDisk.filter { $0.kind == .file }
        let parents = Set(files.map { parent(of: $0.path) }).sorted()
        let heldChildren = parents.isEmpty ? [:] : try Self.heldChildren(of: parents, context: context)

        return try onDisk.filter { source in
            switch source.kind {
            case .file:
                let held = heldChildren[parent(of: source.path)]?[Path(source.path).lastComponent ?? ""]
                return fileDiffers(at: absolutePath(of: source.path, context: context), from: held)
            case .folder:
                return try folderDiffers(at: Path(source.path), isExcluded: isExcluded, context: context)
            }
        }
    }

    private static func absolutePath(of path: String, context: any CommandContext) -> String {
        (context.baseDirectory as NSString).appendingPathComponent(path)
    }

    /// The folder holding `path`, as `folderChildren` names it: empty for the root.
    private static func parent(of path: String) -> String {
        Path(segments: Array(Path(path).segments.dropLast())).string
    }

    /// Whether the file on disk is other than the child the server holds. A child holding
    /// no value is not one a push put there, so there is nothing to push again: a settle
    /// reports it missing, and the follow pushes it.
    private static func fileDiffers(at absolutePath: String, from held: HeldChild?) -> Bool {
        guard let held, held.kind == .file, let heldHash = held.contentHash,
              let bytes = try? Data(contentsOf: URL(fileURLWithPath: absolutePath), options: .mappedIfSafe) else {
            return false
        }
        // A link's mode is not one a push records; what it names is compared by its bytes.
        let modeDiffers = held.symbolicLinkTarget == nil && held.mode != PushedContent.mode(ofFileAt: absolutePath)
        return modeDiffers || Sha256.hash(bytes) != heldHash
    }

    /// Whether a push of the folder would send anything below it: its root on disk, folded
    /// with the dot-named files the server holds there, against the root the server holds.
    private static func folderDiffers(at path: Path, isExcluded: (Path) -> Bool, context: any CommandContext) throws -> Bool {
        let heldRoots = try Self.heldRoots(below: path, context: context)
        var hiddenFiles: [String: [String]] = [:]
        for held in heldRoots.values.sorted(by: { $0.path < $1.path }) where !held.hiddenFiles.isEmpty {
            hiddenFiles[held.path] = held.hiddenFiles
        }
        let onDisk = FolderOnDisk.read(path, under: context.baseDirectory, hiddenFiles: hiddenFiles, excluding: isExcluded)
        // A `.semelignore` that does not read: the push of the folder says which line.
        guard onDisk.ignoreFileProblem == nil else {
            return true
        }
        var decisions: [String: FolderComparison] = [:]
        Self.compare(onDisk, with: heldRoots, into: &decisions)
        return decisions[path.string] != .held
    }
}
