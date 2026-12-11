// FileWildcardMatcher.swift
// SemelNodeKit

import Foundation

public enum FileWildcardEntryKind {
    case file
    case folder
}

/// What the graph says about the name an entry stands for: whether the node behind it is
/// carrying a value, and when it is not, which of the port's reasons stands there.
///
/// One case per state a reader can act on differently. A source that was taken away
/// settles by itself once the collector reaches it; a product whose input failed is a
/// failure to act on; a name nothing has produced anything for is neither, and a graph
/// full of fresh nodes is not a graph full of failures. Folding them onto one word tells
/// the reader nothing.
public enum FileWildcardEntryState: Equatable, Sendable {
    /// The node carries a value: a pushed source, or a product that built.
    case present
    /// A value is on its way, and a reader may wait for it.
    case pending
    /// Nothing has ever produced a value here: a source nobody pushed, a folder nobody
    /// pushed into, or a product whose input is in one of those states.
    case notProduced
    /// A source that was pushed and then removed. The node stands while something still
    /// names it, and goes when the collector reaches it.
    case deleted
    /// The node failed, or something it reads did.
    case failed
}

extension FileWildcardEntryState {
    /// Read by case, never by message text: a reason carrying a sentence is the node's own
    /// failure, and every other reason is its own case precisely so that a reader deciding
    /// what to say asks which case it is.
    public init(_ value: NodeValue) {
        switch value {
        case .value:
            self = .present
        case .noValue(let reason):
            switch reason {
            case .pending:                         self = .pending
            case .initializing, .inputNotProduced: self = .notProduced
            case .deleted:                         self = .deleted
            case .inputInError, .error:            self = .failed
            }
        }
    }
}

public struct FileWildcardEntry {
    public let path: Path                // logical path relative to the file-system root
    public let kind: FileWildcardEntryKind
    /// What the graph says about this name, or `nil` from a lister with no graph behind it.
    public let state: FileWildcardEntryState?
    public let isUnreferenced: Bool
    /// For an entry that is a symbolic link pushed as one, what the link holds: relative to
    /// its folder, as it reads. Only `ExternalFileSystemLister` says so, and only for a link
    /// that stays inside its own folder (`isContained(symbolicLinkTarget:)`) — the links a
    /// bundle holds (B-77). The entry is still the file or folder the link names, walked
    /// as one, so that everything reading a file or walking a folder through the link reads
    /// what it did when a push followed every link; the target is what the fold, a tree and
    /// the export read instead.
    public let symbolicLinkTarget: String?

    public init(path: Path, kind: FileWildcardEntryKind, state: FileWildcardEntryState?, isUnreferenced: Bool,
                symbolicLinkTarget: String? = nil) {
        self.path = path
        self.kind = kind
        self.state = state
        self.isUnreferenced = isUnreferenced
        self.symbolicLinkTarget = symbolicLinkTarget
    }
}

public protocol FileWildcardMatcherInput {
    var rootDirectoryPath: String { get }   // real filesystem path (String for Foundation APIs)
    func allFiles(inDirectoryPath: String) throws -> [FileWildcardEntry]
    /// A dot-named file a path names exactly, which `allFiles` leaves out: nil from a lister
    /// that lists dot-names like any other, or where there is no such file.
    func hiddenFile(named name: String, inDirectoryPath: String) -> FileWildcardEntry?
}

extension FileWildcardMatcherInput {
    public func hiddenFile(named name: String, inDirectoryPath: String) -> FileWildcardEntry? {
        nil
    }
}

// MARK: - FileWildcardMatcher

public final class FileWildcardMatcher {
    private let input: any FileWildcardMatcherInput

    public init(input: some FileWildcardMatcherInput) {
        self.input = input
    }

    /// Find all files and folders matching a wildcard pattern.
    ///
    /// Supports:
    /// - `?`  — matches any single character
    /// - `*`  — matches zero or more characters within a single path segment
    /// - `**` — matches zero or more directory levels (recursive)
    public func findAllMatching(pathOrWildcard: Path) throws -> [FileWildcardEntry] {
        var results: [FileWildcardEntry] = []
        try matchSegments(
            segments: pathOrWildcard.segments,
            segmentIndex: 0,
            currentDirectory: input.rootDirectoryPath,
            currentLogicalPath: .empty,
            results: &results
        )
        return results
    }

    /// Convenience overload accepting a String pattern.
    public func findAllMatching(pathOrWildcard: String) throws -> [FileWildcardEntry] {
        try findAllMatching(pathOrWildcard: Path(pathOrWildcard))
    }

    // MARK: - Private recursive matcher

    private func matchSegments(
        segments: [String],
        segmentIndex: Int,
        currentDirectory: String,
        currentLogicalPath: Path,
        results: inout [FileWildcardEntry]
    ) throws {
        guard segmentIndex < segments.count else {
            return
        }

        let segment = segments[segmentIndex]
        let isLastSegment = segmentIndex == segments.count - 1

        // ── ** (doubleStar) ──────────────────────────────────────────
        // The same meaning as in a formula (`WildcardPath`): zero or more folders, and as
        // the last segment every entry below, at any depth.
        if segment == WildcardPath.anyFolders {
            // ** can match zero directories (skip it) …
            try matchSegments(segments: segments, segmentIndex: segmentIndex + 1,
                              currentDirectory: currentDirectory,
                              currentLogicalPath: currentLogicalPath, results: &results)

            // … or one-or-more directories (recurse into each child dir).
            let children = try input.allFiles(inDirectoryPath: currentDirectory)

            for child in children {
                let childLogicalPath  = currentLogicalPath / child.path
                if isLastSegment {
                    results.append(FileWildcardEntry(path: childLogicalPath, kind: child.kind,
                                                     state: child.state,
                                                     isUnreferenced: child.isUnreferenced,
                                                     symbolicLinkTarget: child.symbolicLinkTarget))
                }
                guard child.kind == .folder else {
                    continue
                }
                let childPhysicalPath = (currentDirectory as NSString).appendingPathComponent(child.path.string)

                try matchSegments(segments: segments, segmentIndex: segmentIndex,
                                  currentDirectory: childPhysicalPath,
                                  currentLogicalPath: childLogicalPath, results: &results)
            }

            return
        }

        // ── Normal or single-star segment ─────────────────────────
        var children = try input.allFiles(inDirectoryPath: currentDirectory)

        // A last segment naming a dot-named file exactly is that file, which a listing
        // leaves out (B-77 item 5): `push app/.all-contributorsrc` pushes what a formula
        // names, while `*`, `**` and a folder still pass over every dot-name.
        if isLastSegment, segment.hasPrefix("."), !segment.contains(where: { $0 == "*" || $0 == "?" }),
           !children.contains(where: { $0.path.string == segment }),
           let hidden = input.hiddenFile(named: segment, inDirectoryPath: currentDirectory) {
            children.append(hidden)
        }

        for child in children {
            guard WildcardSegment.matches(pattern: segment, name: child.path.string) else {
                continue
            }

            let childLogicalPath = currentLogicalPath / child.path

            if isLastSegment {
                results.append(FileWildcardEntry(path: childLogicalPath, kind: child.kind,
                                                 state: child.state,
                                                 isUnreferenced: child.isUnreferenced,
                                                 symbolicLinkTarget: child.symbolicLinkTarget))
            } else if child.kind == .folder {
                let childPhysicalPath = (currentDirectory as NSString).appendingPathComponent(child.path.string)
                try matchSegments(segments: segments, segmentIndex: segmentIndex + 1,
                                  currentDirectory: childPhysicalPath,
                                  currentLogicalPath: childLogicalPath, results: &results)
            }
        }
    }
}

// MARK: - What a push passes over

/// Why a walk of the disk passes over something a folder holds that is not dot-named. A
/// push sends what it can and leaves these out without a word; `put` refuses a folder that
/// holds one, since it could not make the input file system look like the disk there.
public enum PassedOverByPush: Equatable, Sendable {
    /// Where a build exports its products into the tree it pushes.
    case exportFolder
    /// A named pipe, a socket, a device: a push cannot send one and the engine cannot hold one.
    case notAFileOrFolder
    /// A link whose target is not there, or a loop of links.
    case linkToNothing
    /// A link to a folder at or above its own: following it would walk the same tree for ever.
    case linkAboveItself
    /// A folder the disk will not list, which would read as empty.
    case unlisted

    /// Whether what is passed over is a folder, written with a trailing `/` where it is named.
    public var isFolder: Bool {
        switch self {
        case .exportFolder, .linkAboveItself, .unlisted:  return true
        case .notAFileOrFolder, .linkToNothing:           return false
        }
    }

    /// How a person is told, after the path.
    public var description: String {
        switch self {
        case .exportFolder:      return "a build's export folder"
        case .notAFileOrFolder:  return "neither a file nor a folder"
        case .linkToNothing:     return "a link to nothing"
        case .linkAboveItself:   return "a link to a folder above it"
        case .unlisted:          return "a folder that cannot be listed"
        }
    }
}

// MARK: - ExternalFileSystemLister

public final class ExternalFileSystemLister: FileWildcardMatcherInput {
    public let rootDirectoryPath: String

    /// The `.semelignore` rules in force in each folder this lister has listed, by its path
    /// relative to the root, or the error reading one of them: each file is read once for
    /// the lister's life. A reader that has to see an edit to one — `semel-watch`, between
    /// two batches — makes a lister afresh.
    private var rulesByFolder: [Path: Result<PushIgnoreRules, PushIgnoreError>] = [:]
    private let rulesLock = NSLock()

    public init(rootDirectoryPath: String) {
        self.rootDirectoryPath = rootDirectoryPath
    }

    /// What one folder holds as a push lists it.
    public struct Listing {
        /// What a push walks, by name.
        public let entries: [FileWildcardEntry]
        /// Each name it passes over that is not dot-named, and why: what a push of the
        /// folder leaves out without a word, and what `put` refuses to mirror.
        public let passedOver: [(name: String, reason: PassedOverByPush)]
        /// Each name a `.semelignore` leaves out, and the pattern that does: what a push
        /// takes out of `input:` when the server holds it (`FolderOnDisk.leftOut`).
        public let leftOut: [(name: String, match: PushIgnoreMatch)]
    }

    /// Read with `readdir`, whose entries say what each one is: an ordinary file or folder
    /// is listed from that alone, and only a link — or an entry whose type the volume does
    /// not report — costs the calls `entry(named:)` makes. A push lists every folder of the
    /// tree on one thread, and `FileManager` with a `stat` and an `lstat` per entry was most
    /// of what a push of an unchanged tree cost (B-172).
    ///
    /// Throws when a `.semelignore` in force in the folder does not read.
    public func allFiles(inDirectoryPath path: String) throws -> [FileWildcardEntry] {
        try listing(ofDirectoryAt: path)?.entries ?? []
    }

    /// What `allFiles` lists, with what it passes over and what a `.semelignore` leaves out
    /// beside it. Nil when the folder cannot be opened, which `allFiles` reads as empty.
    ///
    /// Every dot-name is left out but a `.semelignore`, which is pushed as any file is and
    /// is never left out by a pattern of its own.
    public func listing(ofDirectoryAt path: String) throws -> Listing? {
        guard let directory = opendir(path) else {
            return nil
        }
        defer { closedir(directory) }
        var realDirectory: String?
        var entries: [FileWildcardEntry] = []
        var passedOver: [(name: String, reason: PassedOverByPush)] = []
        while let pointer = readdir(directory) {
            let type = pointer.pointee.d_type
            let name = withUnsafeBytes(of: pointer.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(pointer.pointee.d_namlen)), as: UTF8.self)
            }
            guard !name.hasPrefix(".") else {
                let real = realDirectory ?? (path as NSString).resolvingSymlinksInPath
                realDirectory = real
                if name == PushIgnore.fileName,
                   let entry = Self.entry(named: name, inDirectoryPath: path, realDirectory: real), entry.kind == .file {
                    entries.append(entry)
                }
                continue
            }
            switch Int32(type) {
            case DT_REG:
                entries.append(FileWildcardEntry(path: Path(name), kind: .file, state: nil, isUnreferenced: false))
            case DT_DIR:
                entries.append(FileWildcardEntry(path: Path(name), kind: .folder, state: nil, isUnreferenced: false))
            case DT_LNK, DT_UNKNOWN:
                let real = realDirectory ?? (path as NSString).resolvingSymlinksInPath
                realDirectory = real
                switch Self.classify(named: name, inDirectoryPath: path, realDirectory: real) {
                case .listed(let entry):         entries.append(entry)
                case .passedOver(let reason):    passedOver.append((name, reason))
                }
            default:
                // A named pipe, a socket, a device: left out, as `classify(named:)` leaves
                // them (B-143).
                passedOver.append((name, .notAFileOrFolder))
            }
        }
        entries.sort { $0.path.string < $1.path.string }
        passedOver.sort { $0.name < $1.name }

        guard let folder = relativeFolder(ofDirectoryAt: path) else {
            return Listing(entries: entries, passedOver: passedOver, leftOut: [])
        }
        let rules = try rules(in: folder)
        guard !rules.files.isEmpty else {
            return Listing(entries: entries, passedOver: passedOver, leftOut: [])
        }
        var leftOut: [(name: String, match: PushIgnoreMatch)] = []
        entries.removeAll { entry in
            guard let match = rules.match(folder / entry.path.string, isFolder: entry.kind == .folder) else {
                return false
            }
            leftOut.append((entry.path.string, match))
            return true
        }
        // Left out by name is left out whatever it is: `put` refuses only what a push
        // cannot send and was not told to leave.
        passedOver.removeAll { passed in
            guard let match = rules.match(folder / passed.name, isFolder: passed.reason.isFolder) else {
                return false
            }
            leftOut.append((passed.name, match))
            return true
        }
        leftOut.sort { $0.name < $1.name }
        return Listing(entries: entries, passedOver: passedOver, leftOut: leftOut)
    }

    // MARK: - What a .semelignore leaves out

    /// The pattern that leaves `path` out, relative to the root, or nil when none does:
    /// asked of each folder on the way, as a walk reaching the path would ask it, so a
    /// path below a folder that is left out is left out with it. `isFolder` says what the
    /// path itself is; everything above it is a folder.
    public func leftOut(_ path: Path, isFolder: Bool) throws -> PushIgnoreMatch? {
        var folder = Path.empty
        for (index, segment) in path.segments.enumerated() {
            let child = folder / segment
            let childIsFolder = index < path.count - 1 || isFolder
            if let match = try rules(in: folder).match(child, isFolder: childIsFolder) {
                return match
            }
            folder = child
        }
        return nil
    }

    /// The rules in force in `folder`, relative to the root: its own `.semelignore` after
    /// those above it, which stop at a locked folder (`PushIgnoreRules`).
    func rules(in folder: Path) throws -> PushIgnoreRules {
        if let known = rulesLock.withLock({ rulesByFolder[folder] }) {
            return try known.get()
        }
        let result: Result<PushIgnoreRules, PushIgnoreError>
        do {
            var inherited = PushIgnoreRules.none
            if !folder.isEmpty, !isLocked(folder) {
                inherited = try rules(in: Path(segments: Array(folder.segments.dropLast())))
            }
            result = .success(try ignoreFile(in: folder).map(inherited.adding) ?? inherited)
        } catch let error as PushIgnoreError {
            result = .failure(error)
        }
        rulesLock.withLock { rulesByFolder[folder] = result }
        return try result.get()
    }

    /// The folder `path` names, relative to the root; nil for one outside it, where no
    /// `.semelignore` is in force.
    private func relativeFolder(ofDirectoryAt path: String) -> Path? {
        guard path != rootDirectoryPath else {
            return .empty
        }
        let prefix = rootDirectoryPath.hasSuffix("/") ? rootDirectoryPath : rootDirectoryPath + "/"
        guard path.hasPrefix(prefix) else {
            return nil
        }
        return Path(String(path.dropFirst(prefix.count)))
    }

    private func absolutePath(of path: Path) -> String {
        path.isEmpty ? rootDirectoryPath : (rootDirectoryPath as NSString).appendingPathComponent(path.string)
    }

    /// Whether `folder` is locked: `<folder>.semel-lock` beside it, a file, the rule a push
    /// widens by and the barrier checks.
    private func isLocked(_ folder: Path) -> Bool {
        var status = stat()
        let lockPath = DependencyLock.lockPath(forDependencyAt: absolutePath(of: folder))
        return stat(lockPath, &status) == 0 && status.st_mode & S_IFMT != S_IFDIR
    }

    /// The `.semelignore` in `folder`, links followed, or nil when there is none.
    private func ignoreFile(in folder: Path) throws -> PushIgnoreFile? {
        let filePath = (absolutePath(of: folder) as NSString).appendingPathComponent(PushIgnore.fileName)
        var status = stat()
        guard stat(filePath, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            return nil
        }
        let bytes: Data
        do {
            bytes = try Data(contentsOf: URL(fileURLWithPath: filePath))
        } catch {
            throw PushIgnoreError.unreadable(file: (folder / PushIgnore.fileName).string, reason: error.localizedDescription)
        }
        return try PushIgnoreFile(text: String(decoding: bytes, as: UTF8.self), folder: folder)
    }

    /// The dot-named file `name` in the folder at `path`, as `allFiles` would list it were
    /// it not dot-named; nil when it is not there or is a folder.
    ///
    /// The rule (B-77 item 5): a dot-name is pushed only when it is asked for by its path —
    /// a formula's `StaticFile(path:)`, which `build` follows when the file is missing, or
    /// `push` naming it — and only as a file. A walk never takes one, so a checkout's
    /// `.git`, `.github` and `.swiftpm` stay where they are, and a vendored folder's fold
    /// and its lock are what they were. A file once pushed is in its folder's root, which
    /// is why a push folding the disk is told which ones the server holds
    /// (`FolderOnDisk.read`'s `hiddenFiles`).
    public func hiddenFile(named name: String, inDirectoryPath path: String) -> FileWildcardEntry? {
        guard name.hasPrefix("."), name != ".", name != "..", !name.contains("/") else {
            return nil
        }
        let realDirectory = (path as NSString).resolvingSymlinksInPath
        guard let entry = Self.entry(named: name, inDirectoryPath: path, realDirectory: realDirectory),
              entry.kind == .file else {
            return nil
        }
        // One a `.semelignore` leaves out is not there for a push. A file that does not read
        // leaves nothing out here: the listing of the same folder, which every reader asks
        // first, throws it.
        if let folder = relativeFolder(ofDirectoryAt: path),
           (try? rules(in: folder).match(folder / name, isFolder: false)) != nil {
            return nil
        }
        return entry
    }

    /// One child of a folder on disk as a push sees it, whatever its name.
    private static func entry(named name: String, inDirectoryPath path: String, realDirectory: String) -> FileWildcardEntry? {
        guard case .listed(let entry) = classify(named: name, inDirectoryPath: path, realDirectory: realDirectory) else {
            return nil
        }
        return entry
    }

    private enum Classified {
        case listed(FileWildcardEntry)
        case passedOver(PassedOverByPush)
    }

    private static func classify(named name: String, inDirectoryPath path: String, realDirectory: String) -> Classified {
        let fullPath = (path as NSString).appendingPathComponent(name)
        // Followed: a link to nothing, or a loop of links, is left out as a missing
        // file is. So is what is neither a file nor a folder — a named pipe, a socket, a
        // device: a push cannot send one and the engine cannot hold one, and a fold that
        // tried to read one would refuse the whole folder over it (B-143).
        var status = stat()
        guard stat(fullPath, &status) == 0 else {
            return .passedOver(.linkToNothing)
        }
        let isDirectory: Bool
        switch status.st_mode & S_IFMT {
        case S_IFDIR: isDirectory = true
        case S_IFREG: isDirectory = false
        default:      return .passedOver(.notAFileOrFolder)
        }
        // A directory entry on disk is the whole story: there is no port behind it to
        // ask, so this lister has no state to report and says so.
        let kind: FileWildcardEntryKind = isDirectory ? .folder : .file
        guard let linkTarget = symbolicLinkTarget(at: fullPath) else {
            return .listed(FileWildcardEntry(path: Path(name), kind: kind, state: nil, isUnreferenced: false))
        }
        // A link that stays inside its own folder is pushed as the link it is, as well
        // as walked: what a bundle holds, `Versions/Current -> A` (B-77). It names
        // something below its own folder, so it is never a cycle.
        if isContained(symbolicLinkTarget: linkTarget) {
            return .listed(FileWildcardEntry(path: Path(name), kind: kind, state: nil, isUnreferenced: false,
                                             symbolicLinkTarget: linkTarget))
        }
        // A symbolic link into a folder above this one is a cycle: following it
        // would walk the same tree without end, growing until memory ran out. A link
        // elsewhere is followed, since a package may keep sources behind one.
        if isDirectory {
            let realChild = (fullPath as NSString).resolvingSymlinksInPath
            if realDirectory == realChild || realDirectory.hasPrefix(realChild + "/") {
                return .passedOver(.linkAboveItself)
            }
        }
        return .listed(FileWildcardEntry(path: Path(name), kind: kind, state: nil, isUnreferenced: false))
    }

    /// What the link at `path` holds, or nil when `path` is not a link. `lstat` rather than
    /// `attributesOfItem`, which reads every attribute of every entry a push lists to
    /// answer this one question.
    private static func symbolicLinkTarget(at path: String) -> String? {
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFLNK else {
            return nil
        }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    /// Whether a link holding `target` stays inside the folder that holds it: relative,
    /// never climbing above that folder with `..`, naming no dot-named component — which a
    /// push leaves out, so the link would name nothing pushed — and naming something below
    /// the folder rather than the folder itself.
    ///
    /// About the link's own folder and not the folder a push was asked for, so that it
    /// reads the same from any root: `prepare` folds `Dependencies/Sparkle` on disk, the
    /// engine folds it inside a push of the whole clone, and the two roots are equal only
    /// if both decide each link alike (B-06). A link inside its own folder is inside every
    /// folder that holds it.
    public static func isContained(symbolicLinkTarget target: String) -> Bool {
        guard !target.hasPrefix("/") else {
            return false
        }
        var depth = 0
        for component in target.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                depth -= 1
                guard depth >= 0 else {
                    return false
                }
            default:
                guard !component.hasPrefix(".") else {
                    return false
                }
                depth += 1
            }
        }
        return depth > 0
    }
}

// MARK: - What a push sends

/// What a push sends for one file `ExternalFileSystemLister` listed: the bytes a reader of
/// the path gets, the mode, and for a link its target. Shared by the client, which sends
/// it, and by anything that has to push exactly as the client does — a test comparing the
/// engine's fold with `prepare`'s.
public struct PushedContent {
    public let bytes: Data
    public let mode: UInt16
    /// The link's target, for a file that is a symbolic link pushed as one.
    public let symbolicLinkTarget: String?

    /// Read from `absolutePath` on disk, links followed: a link's bytes and mode are the
    /// file's it names, so that what reads the pushed file's bytes reads what it read when
    /// a push followed every link.
    public init(ofFileAt absolutePath: String, listedAs entry: FileWildcardEntry) throws {
        bytes = try Data(contentsOf: URL(fileURLWithPath: absolutePath))
        mode  = Self.mode(ofFileAt: absolutePath)
        symbolicLinkTarget = entry.symbolicLinkTarget
    }

    /// The file's permission bits, links followed, or the default when they cannot be read.
    /// Public for the fold on disk, whose file lines carry the mode a push sends (B-132).
    ///
    /// `stat` rather than `FileManager`: it follows links itself, where resolving the path
    /// first cost an `lstat` per component, and a push of a tree asks this of every file.
    /// The bits are the ones `FileManager` reports as `posixPermissions`.
    public static func mode(ofFileAt absolutePath: String) -> UInt16 {
        var status = stat()
        guard stat(absolutePath, &status) == 0 else {
            return FileMetadata.defaultMode
        }
        return UInt16(truncatingIfNeeded: status.st_mode & 0o7777)
    }
}
