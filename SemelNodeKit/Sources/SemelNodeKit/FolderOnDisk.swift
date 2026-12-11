// FolderOnDisk.swift
// SemelNodeKit
//
// A folder on disk as a push sees it: what it would send, in the order it would send it,
// with the content root the engine will publish for each folder once it has (B-132). The
// client compares these roots with the ones the server holds and sends only where they
// differ; `prepare` records the top one in a dependency's lock (B-06). One walk for both,
// so that a push and a lock cannot come to disagree about what a folder folds to.

import Foundation
import SemelDatabaseModels

/// A folder below the tree a push reads, walked as `ExternalFileSystemLister` lists it.
///
/// What is here is what a push sends and nothing else: every name starting with a dot is
/// left out but a `.semelignore`, a file the server already holds under it (`hiddenFiles`)
/// or one the lock beside a locked folder names below it (`DependencyLock.hiddenFiles`);
/// every path a `.semelignore` names is left out (`PushIgnore`); a link inside its own
/// folder is the link it is, any other link is followed unless it points at a folder above
/// it, and a subfolder holding nothing a push would push is left out — a push creates a
/// folder only on the way to a file, or when it is a link.
public struct FolderOnDisk {
    /// Where the folder is, relative to the directory the walk was rooted at: the path a
    /// push sends it under.
    public let path: Path
    /// The root the engine will publish for this folder once what is here has been pushed:
    /// `FolderContentRoot.document(of:)` over the lines below, hashed as the engine interns.
    /// Nil when a file below could not be read, so the root cannot be known; a client then
    /// compares what it can, file by file.
    public let contentRoot: DataObjectHash?
    /// For a folder that is a symbolic link inside its own folder, what the link holds. The
    /// folder above folds the link as that target; the root here is over what the link
    /// names, which a push stores below the link's path as it stores any folder's files.
    public let symbolicLinkTarget: String?
    /// What the folder holds, in the lister's order — by name — which is the order a push
    /// sends it in.
    public let children: [Child]
    /// Every path a `.semelignore` left out of the walk, relative to the directory the walk
    /// was rooted at, in path order: a folder by its own path, with nothing below it
    /// walked. On the folder the walk was asked for; a subfolder's is empty. What a push
    /// compares with what the server holds and the disk fold lacks: a held path the disk
    /// has and a `.semelignore` leaves out is taken out, where one the disk lacks is kept.
    public let leftOut: [Path]
    /// The first `.semelignore` that did not read, on the folder the walk was asked for.
    /// The walk cannot say what a push would send without it, so `contentRoot` is nil and
    /// a push refuses, naming the line.
    public let ignoreFileProblem: PushIgnoreError?

    public enum Child {
        case file(FileOnDisk)
        case folder(FolderOnDisk)
    }

    /// The first file below that could not be read, for a caller that has to refuse to
    /// fold what it cannot see (`FolderContentRoot.root(ofFolderAt:)`).
    public var firstUnreadable: FolderContentRootError? {
        for child in children {
            switch child {
            case .file(let file):
                if let unreadable = file.unreadable {
                    return unreadable
                }
            case .folder(let folder):
                if let unreadable = folder.firstUnreadable {
                    return unreadable
                }
            }
        }
        return nil
    }

    /// Every file and folder link at any depth below, in the order a push sends them —
    /// the order `<folder>/**/*` matches in: what is directly in a folder, by name, and then
    /// what is in each of its subfolders. What `push` sends for a folder the server does
    /// not hold.
    public var entriesToPush: [FileWildcardEntry] {
        var entries: [FileWildcardEntry] = []
        for child in children {
            switch child {
            case .file(let file):
                entries.append(file.entry)
            case .folder(let folder):
                if let linkEntry = folder.linkEntry {
                    entries.append(linkEntry)
                }
            }
        }
        for case .folder(let folder) in children {
            entries.append(contentsOf: folder.entriesToPush)
        }
        return entries
    }

    /// For a folder that is a link pushed as one, the entry a push sends for the link.
    public var linkEntry: FileWildcardEntry? {
        symbolicLinkTarget.map {
            FileWildcardEntry(path: path, kind: .folder, state: nil, isUnreferenced: false, symbolicLinkTarget: $0)
        }
    }

    /// How many files there are at any depth below, links to files included: what a push
    /// counts as files when it sends none of them.
    public var fileCount: Int {
        children.reduce(0) { total, child in
            switch child {
            case .file:               return total + 1
            case .folder(let folder): return total + folder.fileCount + (folder.symbolicLinkTarget == nil ? 0 : 1)
            }
        }
    }
}

/// A file below the tree a push reads.
public struct FileOnDisk {
    /// As the lister gave it, with its path relative to the walk's root: what `push` sends.
    public let entry: FileWildcardEntry
    public let absolutePath: String
    /// The hash of the bytes, by `Sha256`'s rule, as the engine names what it stores. Nil
    /// for a link, which the fold reads as its target and not its bytes, and for a file
    /// that could not be read.
    public let contentHash: DataObjectHash?
    /// The mode a push sends: the file's permission bits, links followed.
    public let mode: UInt16
    public let unreadable: FolderContentRootError?

    public var path: Path {
        entry.path
    }

    public var symbolicLinkTarget: String? {
        entry.symbolicLinkTarget
    }

    /// The bytes' hash for a link too, which a push sends as what it names: compared only
    /// where a folder's root has already said something below it differs.
    public func contentHashFollowingLinks() -> DataObjectHash? {
        if let contentHash {
            return contentHash
        }
        guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: absolutePath), options: .mappedIfSafe) else {
            return nil
        }
        return Sha256.hash(bytes)
    }
}

// MARK: - The walk

extension FolderOnDisk {

    /// The folder at `relativePath` below `baseDirectory`, leaving out every path
    /// `isExcluded` names — the export folder a build writes into the tree it pushes.
    /// `symbolicLinkTarget` is what the folder holds when it is itself a link pushed as one.
    ///
    /// `hiddenFiles` names, by the path of their folder relative to `baseDirectory`, the
    /// dot-named files the server holds there (B-77 item 5): each one still on disk is
    /// walked and folded as any file is, since the engine folds it into its folder's root.
    ///
    /// The walk adds the ones a lock names (B-143): a folder `F` beside `F.semel-lock`, at
    /// or above `relativePath` or anywhere below it, has each dot-named file its lock names
    /// walked as well. Those are the resources its manifest declares, which `prepare` folded
    /// into the lock's root; read here, a push of the folder sends them, so the engine's
    /// root and the lock's agree by construction. `prepare`'s own fold of a vendored folder
    /// is the folder alone, with no lock above it, and is told the same names.
    ///
    /// `onFilesRead` is told how many of the listed files have been read, out of how many:
    /// once when the listing is done, every `filesReadBetweenReports` files after, and once
    /// at the end. It is called under a lock, one call at a time, from whichever thread read
    /// the file — what a client draws a count from while it waits.
    ///
    /// `onPassedOver` is told, once the listing is done and in path order, of each thing the
    /// walk leaves out that is not dot-named (`PassedOverByPush`): what `put` refuses to
    /// mirror.
    public static func read(_ relativePath: Path, under baseDirectory: String, symbolicLinkTarget: String? = nil,
                            hiddenFiles: [String: [String]] = [:],
                            excluding isExcluded: (Path) -> Bool = { _ in false },
                            onFilesRead: ((_ read: Int, _ total: Int) -> Void)? = nil,
                            onPassedOver: ((_ path: Path, _ reason: PassedOverByPush) -> Void)? = nil) -> FolderOnDisk {
        let lister = ExternalFileSystemLister(rootDirectoryPath: baseDirectory)
        let absolutePath = relativePath.isEmpty ? baseDirectory
                                                : (baseDirectory as NSString).appendingPathComponent(relativePath.string)
        var hiddenFiles = hiddenFiles
        var lockedFolder = Path.empty
        for segment in relativePath.segments {
            lockedFolder = lockedFolder / segment
            let lockPath = (baseDirectory as NSString).appendingPathComponent(DependencyLock.lockPath(forDependencyAt: lockedFolder.string))
            addHiddenFiles(ofLockAt: lockPath, lockedFolder: lockedFolder, to: &hiddenFiles)
        }

        // Listed first, read after, and read on every core: opening and hashing each file
        // is most of what a push of an unchanged tree costs the client, and the files are
        // independent of one another.
        var walk = Walk()
        let listed = list(absolutePath: absolutePath, relativePath: relativePath, symbolicLinkTarget: symbolicLinkTarget,
                          lister: lister, hiddenFiles: hiddenFiles, isExcluded: isExcluded, walk: &walk)
        if let onPassedOver {
            walk.passedOver.sorted { $0.path.string < $1.path.string }.forEach { onPassedOver($0.path, $0.reason) }
        }
        let folded = fold(listed, files: FileOnDisk.readConcurrently(walk.pending, onFilesRead: onFilesRead))
        return FolderOnDisk(path: folded.path, contentRoot: walk.ignoreFileProblem == nil ? folded.contentRoot : nil,
                            symbolicLinkTarget: folded.symbolicLinkTarget, children: folded.children,
                            leftOut: walk.leftOut.sorted { $0.string < $1.string },
                            ignoreFileProblem: walk.ignoreFileProblem)
    }

    /// What a walk gathers as it lists, beside the tree.
    private struct Walk {
        /// The files to read, in the order listed.
        var pending: [(entry: FileWildcardEntry, absolutePath: String)] = []
        var passedOver: [(path: Path, reason: PassedOverByPush)] = []
        var leftOut: [Path] = []
        var ignoreFileProblem: PushIgnoreError?
    }

    /// How many files a read gets through between two calls of its `onFilesRead`: often
    /// enough for a count a person watches, rare enough that the lock the readers share to
    /// make the call is not what they wait on.
    public static let filesReadBetweenReports = 256

    /// The folder at `absolutePath`, as its own root: what `prepare` folds a vendored
    /// dependency from, with the dot-named files its lock names (`hiddenFiles`, relative to
    /// the folder) walked as a push of the folder walks them.
    public static func read(folderAt absolutePath: String, hiddenFiles: [String] = []) -> FolderOnDisk {
        let lock = DependencyLock(contentRoot: "", fold: "", hiddenFiles: hiddenFiles)
        return read(.empty, under: absolutePath, hiddenFiles: lock.hiddenFilesByFolder())
    }

    /// A folder as listed, before any file in it has been read: its files by their place
    /// in the walk's list of files to read.
    private struct ListedFolder {
        let path: Path
        let symbolicLinkTarget: String?
        var children: [ListedChild]
    }

    private enum ListedChild {
        case file(index: Int)
        case folder(ListedFolder)
    }

    /// Adds the dot-named files the lock at `lockPath` names below `lockedFolder`, when there
    /// is a lock there that reads; a lock that does not read names none, and the barrier
    /// refuses what it was to lock.
    private static func addHiddenFiles(ofLockAt lockPath: String, lockedFolder: Path, to hiddenFiles: inout [String: [String]]) {
        guard let data = FileManager.default.contents(atPath: lockPath),
              let lock = try? DependencyLock.parse(String(decoding: data, as: UTF8.self)) else {
            return
        }
        hiddenFiles.merge(lock.hiddenFilesByFolder(under: lockedFolder)) { held, named in held + named.filter { !held.contains($0) } }
    }

    private static func list(absolutePath: String, relativePath: Path, symbolicLinkTarget: String?,
                             lister: ExternalFileSystemLister, hiddenFiles: [String: [String]], isExcluded: (Path) -> Bool,
                             walk: inout Walk) -> ListedFolder {
        var folder = ListedFolder(path: relativePath, symbolicLinkTarget: symbolicLinkTarget, children: [])
        let listing: ExternalFileSystemLister.Listing?
        do {
            listing = try lister.listing(ofDirectoryAt: absolutePath)
        } catch {
            if walk.ignoreFileProblem == nil {
                walk.ignoreFileProblem = error as? PushIgnoreError
                    ?? .unreadable(file: (relativePath / PushIgnore.fileName).string, reason: "\(error)")
            }
            return folder
        }
        guard let listing else {
            walk.passedOver.append((relativePath, .unlisted))
            return folder
        }
        walk.passedOver.append(contentsOf: listing.passedOver.map { (relativePath / $0.name, $0.reason) })
        walk.leftOut.append(contentsOf: listing.leftOut.map { relativePath / $0.name })
        var entries = listing.entries
        var hiddenFiles = hiddenFiles
        let names = Set(entries.map(\.path.string))
        for entry in entries where entry.kind == .folder
            && names.contains(DependencyLock.lockPath(forDependencyAt: entry.path.string)) {
            let lockPath = (absolutePath as NSString).appendingPathComponent(DependencyLock.lockPath(forDependencyAt: entry.path.string))
            addHiddenFiles(ofLockAt: lockPath, lockedFolder: relativePath / entry.path.string, to: &hiddenFiles)
        }
        // A dot-named file the server holds or a lock names is walked as any file is,
        // unless the listing has it already — a `.semelignore` — or a `.semelignore` leaves
        // it out, which the lister says by finding nothing.
        var hidden: [FileWildcardEntry] = []
        for name in hiddenFiles[relativePath.string] ?? [] where !names.contains(name) {
            if let entry = lister.hiddenFile(named: name, inDirectoryPath: absolutePath) {
                hidden.append(entry)
                continue
            }
            if (try? lister.leftOut(relativePath / name, isFolder: false)) != nil {
                walk.leftOut.append(relativePath / name)
            }
        }
        if !hidden.isEmpty {
            entries = (entries + hidden).sorted { $0.path.string < $1.path.string }
        }
        for listed in entries {
            let name          = listed.path.string
            let childRelative = relativePath / name
            guard !isExcluded(childRelative) else {
                walk.passedOver.append((childRelative, .exportFolder))
                continue
            }
            let childAbsolute = (absolutePath as NSString).appendingPathComponent(name)
            switch listed.kind {
            case .file:
                let entry = FileWildcardEntry(path: childRelative, kind: .file, state: nil, isUnreferenced: false,
                                              symbolicLinkTarget: listed.symbolicLinkTarget)
                folder.children.append(.file(index: walk.pending.count))
                walk.pending.append((entry, childAbsolute))
            case .folder:
                let subfolder = list(absolutePath: childAbsolute, relativePath: childRelative,
                                     symbolicLinkTarget: listed.symbolicLinkTarget, lister: lister,
                                     hiddenFiles: hiddenFiles, isExcluded: isExcluded, walk: &walk)
                folder.children.append(.folder(subfolder))
            }
        }
        return folder
    }

    /// The fold over a listed folder, now that its files have been read.
    private static func fold(_ listed: ListedFolder, files: [FileOnDisk]) -> FolderOnDisk {
        var children: [Child] = []
        var lines: [(name: String, kind: FolderChildKind, content: FolderChildContent)] = []
        var foldable = true

        for child in listed.children {
            switch child {
            case .file(let index):
                let file = files[index]
                let name = file.path.lastComponent ?? ""
                children.append(.file(file))
                // A link, to a file or to a folder, is what it holds, and what it names is
                // folded where it is.
                if let target = file.symbolicLinkTarget {
                    lines.append((name, .link, .symbolicLinkTarget(target)))
                    continue
                }
                guard let hash = file.contentHash else {
                    foldable = false
                    continue
                }
                lines.append((name, .file, .file(hash: hash, mode: file.mode)))

            case .folder(let listedSubfolder):
                let subfolder = fold(listedSubfolder, files: files)
                let name = subfolder.path.lastComponent ?? ""
                if let target = subfolder.symbolicLinkTarget {
                    lines.append((name, .link, .symbolicLinkTarget(target)))
                }
                // A link stands whatever it names; any other folder is pushed only on the
                // way to something below it.
                guard subfolder.symbolicLinkTarget != nil || !subfolder.children.isEmpty else {
                    continue
                }
                children.append(.folder(subfolder))
                guard subfolder.symbolicLinkTarget == nil else {
                    continue
                }
                guard let subfolderRoot = subfolder.contentRoot else {
                    foldable = false
                    continue
                }
                lines.append((name, .folder, .hash(subfolderRoot)))
            }
        }

        let contentRoot = foldable ? Sha256.hash(Data(FolderContentRoot.document(of: lines).utf8)) : nil
        return FolderOnDisk(path: listed.path, contentRoot: contentRoot, symbolicLinkTarget: listed.symbolicLinkTarget,
                            children: children, leftOut: [], ignoreFileProblem: nil)
    }
}

extension FileOnDisk {

    /// Each of `entries`, paths relative to `baseDirectory`, read and hashed on every core as
    /// a folder's files are, in the order given: what a push compares the files a wildcard
    /// matched one by one with what the server holds (B-170). `onFilesRead` is told as
    /// `FolderOnDisk.read`'s is.
    public static func read(_ entries: [FileWildcardEntry], under baseDirectory: String,
                            onFilesRead: ((_ read: Int, _ total: Int) -> Void)? = nil) -> [FileOnDisk] {
        let pending = entries.map { entry in
            (entry: entry, absolutePath: (baseDirectory as NSString).appendingPathComponent(entry.path.string))
        }
        return readConcurrently(pending, onFilesRead: onFilesRead)
    }

    /// Opening and hashing each file is most of what a push of an unchanged tree costs the
    /// client, and the files are independent of one another.
    static func readConcurrently(_ pending: [(entry: FileWildcardEntry, absolutePath: String)],
                                 onFilesRead: ((_ read: Int, _ total: Int) -> Void)?) -> [FileOnDisk] {
        let total = pending.count
        let progressLock = NSLock()
        var filesRead = 0
        onFilesRead?(0, total)
        var files = [FileOnDisk?](repeating: nil, count: total)
        files.withUnsafeMutableBufferPointer { slots in
            DispatchQueue.concurrentPerform(iterations: total) { index in
                slots[index] = FileOnDisk(listedAs: pending[index].entry, at: pending[index].absolutePath)
                guard let onFilesRead else {
                    return
                }
                progressLock.withLock {
                    filesRead += 1
                    if filesRead % FolderOnDisk.filesReadBetweenReports == 0, filesRead < total {
                        onFilesRead(filesRead, total)
                    }
                }
            }
        }
        if total > 0 {
            onFilesRead?(total, total)
        }
        return files.compactMap { $0 }
    }

    /// Reads and hashes the file, unless it is a link, whose bytes the fold does not read.
    init(listedAs entry: FileWildcardEntry, at absolutePath: String) {
        self.entry        = entry
        self.absolutePath = absolutePath
        self.mode         = PushedContent.mode(ofFileAt: absolutePath)

        guard entry.symbolicLinkTarget == nil else {
            contentHash = nil
            unreadable  = nil
            return
        }
        do {
            let bytes = try Data(contentsOf: URL(fileURLWithPath: absolutePath), options: .mappedIfSafe)
            contentHash = Sha256.hash(bytes)
            unreadable  = nil
        } catch {
            contentHash = nil
            unreadable  = .unreadable(path: absolutePath, reason: error.localizedDescription)
        }
    }
}
