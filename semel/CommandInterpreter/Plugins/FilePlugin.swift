// FilePlugin.swift
// semel
//
// Handles: push, put, rm / remove, cp / copy, export

import Foundation
import SemelNodeKit
import SemelProtocol

final class FilePlugin: CommandPlugin {

    let verbs: Set<String> = ["push", "put", "rm", "remove", "cp", "copy", "export"]

    func handle(verb: String, tokens: [String], context: any CommandContext) throws {
        switch verb {
        case "push":
            guard !tokens.isEmpty else {
                throw CommandParserError.missingArgument(command: "push", expected: "pathOrWildcard")
            }
            try handlePush(externalPathsOrWildcards: tokens, context: context)

        case "put":
            guard !tokens.isEmpty else {
                throw CommandParserError.missingArgument(command: "put", expected: "pathOrWildcard")
            }
            try handlePush(externalPathsOrWildcards: tokens, replacing: true, context: context)

        case "rm", "remove":
            guard !tokens.isEmpty else {
                throw CommandParserError.missingArgument(command: "rm", expected: "pathOrWildcard")
            }
            try handleRemove(pathsOrWildcards: tokens, context: context)

        case "cp", "copy":
            let (folder, remaining) = parseOptionalFileSystemFlag(tokens: tokens)
            guard remaining.count >= 1 else {
                throw CommandParserError.missingArgument(command: "cp",
                                                         expected: "pathOrWildcard [destinationPath]")
            }
            try handleCopy(folder: folder, pathOrWildcard: remaining[0],
                           destinationPath: remaining.count >= 2 ? remaining[1] : nil,
                           context: context)

        case "export":
            try handleExport(tokens: tokens, context: context)

        default:
            break
        }
    }

    // MARK: - push

    /// Several paths are one push: one batch, one work list — so a file two of them reach
    /// is sent once — and one report, which counts rather than names once the list is
    /// long. What `semel-watch` issues for a burst of saves; a path that matches nothing is
    /// reported and the rest are pushed.
    ///
    /// `replacing` is `put`, named for HTTP's PUT, which replaces what is at a path: the
    /// same push, and in its batch an `rm` of what the server holds where the push looked
    /// and the disk no longer has — below each folder it pushes, and a path it names that
    /// is gone from the disk. A push only adds (AGENTS.md, "A push only adds"), so making
    /// `input:` look like the disk is a command of its own, as `semel-watch` does at
    /// launch, rather than something `push` or `build` does.
    private func handlePush(externalPathsOrWildcards arguments: [String], replacing: Bool = false,
                            context: any CommandContext) throws {
        let verb = replacing ? "put" : "push"
        // A `.semelignore` that does not read leaves the push unable to say what it would
        // send, so it sends nothing, and says which line.
        do {
            try push(externalPathsOrWildcards: arguments, replacing: replacing, context: context)
        } catch let problem as PushIgnoreError {
            context.outputError("\(verb): \(problem); nothing was sent")
        }
    }

    private func push(externalPathsOrWildcards arguments: [String], replacing: Bool,
                      context: any CommandContext) throws {
        let verb = replacing ? "put" : "push"
        // Said from the first moment: matching a wildcard over a large tree walks all of it
        // before the first file is read. Erased before the push's own lines, and on every
        // way out, a thrown failure's included.
        context.showPushStatus(.reading(read: 0, total: nil))
        defer { context.pushStatusEnded() }
        let lister  = ExternalFileSystemLister(rootDirectoryPath: context.baseDirectory)
        let matcher = FileWildcardMatcher(input: lister)
        var entries: [FileWildcardEntry] = []
        // `put`: a path named outright that the disk lacks and the server holds, written
        // as a push names what the disk lacks, a folder with a trailing `/`.
        var namedAndGone: [String] = []
        // A path named outright that a `.semelignore` leaves out and the server holds, to be
        // taken out as one a push of its folder takes out.
        var namedAndLeftOut: [String] = []
        for externalPathOrWildcard in arguments {
            // A path on disk, read as a place under the base (`pathUnderBase`): relative from
            // the session's current directory, absolute or from `~` as it is. Anywhere else —
            // `..` past the base's root among them — it is refused, never read as the place of
            // that name inside the base. The base itself is everything at its root.
            guard let underBase = ExternalPathSanitizer.pathUnderBase(externalPathOrWildcard,
                                                                      baseDirectory: context.baseDirectory,
                                                                      currentDirectory: context.currentDirectoryPath) else {
                context.outputError("\(verb): \(externalPathOrWildcard): only paths under \(context.baseDirectory) can be pushed")
                continue
            }
            // `put .` mirrors the base as a folder: `*` matches only what the disk holds, so
            // it could never take out a file gone from the base's top level.
            if replacing, underBase.isEmpty {
                entries.append(FileWildcardEntry(path: .empty, kind: .folder, state: nil, isUnreferenced: false))
                continue
            }
            let effectiveWildcard = underBase.isEmpty ? Path("*") : underBase

            let matched = try matcher.findAllMatching(pathOrWildcard: effectiveWildcard)
            guard !matched.isEmpty else {
                // A path a `.semelignore` leaves out is not there for a push, as one the disk
                // lacks is not; what the server holds of it goes, as a push of the folder
                // would take it.
                if let leftOut = try Self.leftOut(named: effectiveWildcard, lister: lister) {
                    if let kind = try Self.heldKind(ofNamed: effectiveWildcard, context: context) {
                        namedAndLeftOut.append(kind == .folder ? effectiveWildcard.string + "/" : effectiveWildcard.string)
                        continue
                    }
                    context.outputError("\(verb): \(externalPathOrWildcard): left out by \(leftOut)")
                    continue
                }
                if replacing, let kind = try Self.heldKind(ofNamed: effectiveWildcard, context: context) {
                    namedAndGone.append(kind == .folder ? effectiveWildcard.string + "/" : effectiveWildcard.string)
                    continue
                }
                context.outputError("\(verb): \(externalPathOrWildcard): no such file or directory")
                continue
            }
            entries.append(contentsOf: matched)
        }
        guard !entries.isEmpty || !namedAndGone.isEmpty || !namedAndLeftOut.isEmpty else {
            return
        }

        // A locked folder the push reaches is pushed whole, as `push <folder>` sends it: its
        // lock declares all it holds, so a part of it is refused at the commit (B-164).
        let wholeLocked = try Self.wholeLockedFolders(reachedBy: entries, matcher: matcher,
                                                      baseDirectory: context.baseDirectory, context: context)
        if !wholeLocked.folders.isEmpty {
            entries = wholeLocked.entries
            let folders = wholeLocked.folders.map(\.string)
            context.outputMessage(folders.count == 1 ? "Pushing \(folders[0]) whole: it is locked"
                                                     : "Pushing \(Self.named(folders)) whole: they are locked")
        }

        // Where a build exported its products is not a source, however the tree above it
        // is pushed. Named only when it was all the push asked for: a push of the tree
        // leaves it out without comment.
        let exclusions = context.pushExclusions
        let isExcluded = { (path: Path) in
            exclusions.contains { path.string == $0 || path.string.hasPrefix($0 + "/") }
        }

        // Decide the whole work list before pushing any of it, so a file that is matched
        // twice is still pushed once. A wildcard reaching into subdirectories matches a
        // directory *and* the files inside it, and pushing a directory means pushing its
        // contents — so both readings arrive at the same file. Pushing as we matched would
        // report the second arrival as "[no change]" against a file nothing had changed,
        // which makes the report describe the matching rather than what happened.
        var alreadyQueued = Set<String>()
        var work: [PushWork] = []
        var notOnDisk: [String] = []
        var comparedFolders: [Path] = []
        var matchedFiles = Set<String>()
        var passedOver: [String] = []
        var leftOutHeld = namedAndLeftOut
        for entry in entries {
            // A folder inside one already compared was queued with it: comparing it again
            // would only ask the server the same question about part of the same tree.
            let covered = comparedFolders.contains { entry.path.segments.starts(with: $0.segments) }
            guard !covered else {
                continue
            }
            let plan = try expand(entry, excluding: isExcluded, lister: lister, context: context)
            switch entry.kind {
            case .folder: comparedFolders.append(entry.path)
            case .file:   matchedFiles.insert(entry.path.string)
            }
            notOnDisk.append(contentsOf: plan.notOnDisk)
            passedOver.append(contentsOf: plan.passedOver)
            leftOutHeld.append(contentsOf: plan.leftOutHeld)
            for item in plan.work where alreadyQueued.insert(item.entry.path.string).inserted {
                work.append(item)
            }
        }

        // `put` makes the input file system look like the disk below what it names, which
        // it cannot do where the push leaves something out: refused before anything is sent
        // or taken out. An export folder a wildcard matched is one of them.
        if replacing {
            let matchedExportFolders = entries.filter { isExcluded($0.path) && $0.kind == .folder }
                .map { "\($0.path.string)/ (\(PassedOverByPush.exportFolder.description))" }
            let refused = Array(Set(passedOver + matchedExportFolders)).sorted()
            guard refused.isEmpty else {
                context.outputError("\(verb): \(arguments.joined(separator: " ")) holds what a push cannot send: "
                                    + refused.joined(separator: ", ") + "; nothing was put")
                return
            }
        }

        let excluded = work.filter { isExcluded($0.entry.path) }
        if !excluded.isEmpty {
            work.removeAll { isExcluded($0.entry.path) }
            if work.isEmpty {
                context.outputError("\(verb): \(arguments.joined(separator: " ")): a build's export folder is never pushed")
                return
            }
        }

        work = try Self.sparingHeld(matchedFiles, in: work, context: context)

        // `put` takes out all the push found gone, which covers what a new lock takes.
        let replaced = replacing ? TakenOut.nothing
                                 : Self.replacedByTheirLocks(work: work, notOnDisk: notOnDisk,
                                                             baseDirectory: context.baseDirectory)
        let gone = replacing ? Self.goneFromDisk(namedAndGone + notOnDisk, baseDirectory: context.baseDirectory)
                                 : TakenOut.nothing
        let kept = notOnDisk.filter { !replaced.reportedPaths.contains($0) && !gone.reportedPaths.contains($0) }
        let leftOut = Self.leftOut(leftOutHeld)

        // One batch around the whole push, so the engine coalesces its work signals; and so
        // a push nobody wrapped in `begin` … `commit` is checked against the locks as one
        // change, and refused whole when it moves a locked folder (B-146).
        //
        // The count is said once the batch's fate is known: `Pushed` when the push's own
        // batch committed, `Sent` and pending when a batch the user opened holds it, and,
        // when the barrier refused it, what was sent and that none of it stands, ahead of
        // the refusal's reasons.
        let heldByOpenBatch = context.openBatchDepth > 0
        var tally = PushTally()
        do {
            try context.inBatchOfItsOwn {
                // Said as part of the push, whose own lines say whether its batch stood: the
                // removal goes with the push when the barrier refuses it.
                if let counts = replaced.counts {
                    context.outputMessage("Locked anew: \(Self.named(replaced.folders.map(\.string))); with the push, "
                                          + "taking out \(counts) the copy no longer holds: "
                                          + Self.named(replaced.reportedPaths))
                    try remove(replaced.removals.map(\.string), under: .empty, reportsRemoval: false, context: context)
                }
                if let counts = gone.counts {
                    context.outputMessage("Taking out \(counts) the disk no longer has: " + Self.named(gone.reportedPaths))
                    try remove(gone.removals.map(\.string), under: .empty, reportsRemoval: false, context: context)
                }
                if let counts = leftOut.counts {
                    context.outputMessage("Taking out \(counts) a .semelignore leaves out: " + Self.named(leftOut.reportedPaths))
                    try remove(leftOut.removals.map(\.string), under: .empty, reportsRemoval: false, context: context)
                }
                try push(work, notOnDisk: kept, tally: &tally, context: context)
                // The commit is one reply, sent when the barrier has judged the whole batch:
                // there is nothing to count while it comes, so the line says it waits. A
                // batch the user opened commits nothing here.
                if !heldByOpenBatch {
                    context.showPushStatus(.committing(files: tally.files))
                }
            }
        } catch let failure as ServerError {
            context.pushStatusEnded()
            guard case .batchRejected = failure.response else {
                throw failure
            }
            throw ServerError(response: failure.response,
                              lead:     "\(verb): \(tally.counts ?? "nothing") sent, and none of it committed")
        }
        context.pushStatusEnded()
        guard !tally.namedEachPath, let counts = tally.counts else {
            return
        }
        let unchanged = tally.unchanged > 0 ? ", \(tally.unchanged) unchanged" : ""
        context.outputMessage(heldByOpenBatch ? "Sent \(counts)\(unchanged), pending the commit" : "Pushed \(counts)\(unchanged)")
    }

    /// The matched entries with every locked folder they reach in part put whole in place
    /// of what they matched below it, and those folders (B-164).
    ///
    /// A folder `F` is locked when `F.semel-lock` is beside it on disk, the rule the
    /// barrier applies in `input:`. The lock records the content root of all `F` holds, so
    /// the commit refuses a batch that leaves `F` holding anything else, and a push of part
    /// of it — `push **/*.*`, which matches no `LICENSE`, or a list of files — can only be
    /// refused, naming two hashes. So an entry below `F`, or `F`'s lock itself, stands for
    /// `F` whole, read from the disk as `push F` reads it. The lock counts when the server
    /// does not hold it as the disk has it: a lock pushed anew names its folder, and one
    /// pushed alone after `prepare` re-vendored a copy is refused unless the copy comes
    /// with it. A lock the server holds as it is changes nothing below it, which is what
    /// lets `semel-watch` push a tree's locks while it leaves the locked folders alone. A
    /// folder the push already sends whole, or one inside such a folder, is left as it is,
    /// and so is everything outside `F`: the widening is the lock's, and goes no further
    /// than the folder the lock names.
    ///
    /// The nearest locked folder above an entry is the one widened, as it is the one the
    /// barrier checks the entry against.
    private static func wholeLockedFolders(reachedBy entries: [FileWildcardEntry], matcher: FileWildcardMatcher,
                                           baseDirectory: String,
                                           context: any CommandContext) throws -> (entries: [FileWildcardEntry], folders: [Path]) {
        var lockedByFolder: [Path: Bool] = [:]
        func isLocked(_ folder: Path) -> Bool {
            if let known = lockedByFolder[folder] {
                return known
            }
            let folderOnDisk = (baseDirectory as NSString).appendingPathComponent(folder.string)
            var isFolder: ObjCBool = false
            var lockIsFolder: ObjCBool = false
            let locked = !folder.isEmpty
                && FileManager.default.fileExists(atPath: folderOnDisk, isDirectory: &isFolder) && isFolder.boolValue
                && FileManager.default.fileExists(atPath: DependencyLock.lockPath(forDependencyAt: folderOnDisk),
                                                  isDirectory: &lockIsFolder) && !lockIsFolder.boolValue
            lockedByFolder[folder] = locked
            return locked
        }

        let pushedWhole = entries.filter { $0.kind == .folder }.map(\.path)
        func isPushedWhole(_ folder: Path) -> Bool {
            pushedWhole.contains { folder.segments.starts(with: $0.segments) }
        }

        // The locked folder each entry stands for, when it stands for one.
        func lockedFolder(reachedBy entry: FileWildcardEntry) -> Path? {
            if entry.kind == .file, let folder = DependencyLock.dependencyPath(lockedBy: entry.path), isLocked(folder) {
                return folder
            }
            var candidate = entry.path.deletingLastComponent
            while let folder = candidate, !folder.isEmpty {
                if isLocked(folder) {
                    return folder
                }
                candidate = folder.deletingLastComponent
            }
            return nil
        }

        // A folder reached below is widened; one reached only by its lock, only when the
        // server does not hold that lock as the disk has it.
        var reachedBelow: Set<Path> = []
        var reachedByLock: Set<Path> = []
        for entry in entries {
            guard let folder = lockedFolder(reachedBy: entry), !isPushedWhole(folder) else {
                continue
            }
            if entry.path.hasPrefix(folder) {
                reachedBelow.insert(folder)
            } else {
                reachedByLock.insert(folder)
            }
        }
        let toWiden = reachedBelow.union(try locksNotHeld(reachedByLock.subtracting(reachedBelow),
                                                          baseDirectory: baseDirectory, context: context))

        var widened: [Path] = []
        var folderEntries: [Path: FileWildcardEntry] = [:]
        var result: [FileWildcardEntry] = []
        for entry in entries {
            guard let folder = lockedFolder(reachedBy: entry), toWiden.contains(folder) else {
                result.append(entry)
                continue
            }
            let isBelow = entry.path != folder && entry.path.hasPrefix(folder)
            if folderEntries[folder] == nil {
                guard let folderEntry = try matcher.findAllMatching(pathOrWildcard: folder)
                        .first(where: { $0.path == folder && $0.kind == .folder }) else {
                    result.append(entry)
                    continue
                }
                folderEntries[folder] = folderEntry
                widened.append(folder)
                if !isBelow {
                    result.append(entry)
                }
                result.append(folderEntry)
                continue
            }
            if !isBelow {
                result.append(entry)
            }
        }
        return (result, widened)
    }

    /// The folders among `candidates` whose lock on disk the server does not hold byte for
    /// byte: a lock pushed anew, which says the folder beside it changed with it. A lock
    /// pushed as the server holds it says nothing new, and `semel-watch`, which mirrors a
    /// tree with its locked folders left out, pushes every lock its folders hold.
    private static func locksNotHeld(_ candidates: Set<Path>, baseDirectory: String,
                                     context: any CommandContext) throws -> Set<Path> {
        guard !candidates.isEmpty else {
            return []
        }
        let lockedFolders = candidates.sorted { $0.string < $1.string }
        let parents = Set(lockedFolders.map { ($0.deletingLastComponent ?? .empty).string }).sorted()
        let held = try heldChildren(of: parents, context: context)
        return Set(lockedFolders.filter { folder in
            guard let name = folder.lastComponent else {
                return false
            }
            let lock = DependencyLock.lockPath(forDependencyAt: folder.string)
            let lockName = DependencyLock.lockPath(forDependencyAt: name)
            guard let bytes = FileManager.default.contents(atPath: (baseDirectory as NSString).appendingPathComponent(lock)),
                  let heldHash = held[(folder.deletingLastComponent ?? .empty).string]?[lockName]?.contentHash else {
                return true
            }
            return Sha256.hash(bytes) != heldHash
        })
    }

    /// What a push that brings a lock removes below the folder the lock locks (B-162).
    ///
    /// A lock is a statement about the whole folder beside it: `prepare` writes a copy and
    /// its lock together, and the lock's root is the copy's and nothing else. A push only
    /// adds, so a copy re-vendored with fewer files — a release that renamed or dropped
    /// some — would leave the old copy's files in `input:` below the new one, the folder's
    /// pushed root would fold them, and the barrier would refuse every later push of the
    /// tree, the lock included. So a push that sends a lock the server does not hold as
    /// the disk has it mirrors that folder, as `semel-watch` does on a change to a lock:
    /// what the server holds there and the disk does not is removed in the push's batch,
    /// and the barrier at `commit` judges the folder as the lock describes it. The
    /// removal is the lock's, a file the user put there; a push that brings no new lock
    /// removes nothing, below a locked folder or anywhere else.
    ///
    /// Only paths absent from the disk (`removable`).
    private static func replacedByTheirLocks(work: [PushWork], notOnDisk: [String],
                                             baseDirectory: String) -> TakenOut {
        var folders: [Path] = []
        for case .send(let entry) in work where entry.kind == .file && entry.symbolicLinkTarget == nil {
            guard let folder = DependencyLock.dependencyPath(lockedBy: entry.path) else {
                continue
            }
            folders.append(folder)
        }
        guard !folders.isEmpty else {
            return .nothing
        }

        var replacedFolders: Set<Path> = []
        var removals: [Path] = []
        var reported: [String] = []
        for held in notOnDisk {
            guard let path = removable(held, baseDirectory: baseDirectory),
                  let folder = folders.first(where: { path != $0 && path.hasPrefix($0) }) else {
                continue
            }
            replacedFolders.insert(folder)
            removals.append(path)
            reported.append(held)
        }
        return TakenOut(folders: folders.filter { replacedFolders.contains($0) }, removals: removals,
                        reportedPaths: reported)
    }

    /// What `put` takes out: every path the push found held and gone from the disk
    /// that `removable` lets it remove. A folder's path covers what is below it, and the
    /// push names only the topmost of what is gone, so nothing is removed twice.
    private static func goneFromDisk(_ held: [String], baseDirectory: String) -> TakenOut {
        var removals: [Path] = []
        var reported: [String] = []
        for path in held {
            guard let removal = removable(path, baseDirectory: baseDirectory) else {
                continue
            }
            removals.append(removal)
            reported.append(path)
        }
        return TakenOut(folders: [], removals: removals, reportedPaths: reported)
    }

    /// The path to `rm` for one the push names as gone (`folder/` for a folder), or nil
    /// when it is not a push's to take.
    ///
    /// Only a path absent from the disk, by `lstat`: a dot-named folder the walk does not
    /// list is still there.
    ///
    /// ISSUE: a name holding `*` or `?` is left alone and stays reported as kept, since
    /// `rm` reads its argument as a wildcard and would take its siblings too.
    private static func removable(_ held: String, baseDirectory: String) -> Path? {
        guard !held.contains("*"), !held.contains("?") else {
            return nil
        }
        let path = Path(held.hasSuffix("/") ? String(held.dropLast()) : held)
        var status = stat()
        let absolute = (baseDirectory as NSString).appendingPathComponent(path.string)
        guard lstat(absolute, &status) != 0, errno == ENOENT else {
            return nil
        }
        return path
    }

    /// What a push takes out in its batch: below the folders whose new locks it brings, or
    /// everything gone from the disk for `put`. The locked folders, the paths removed,
    /// and those paths as a push names what the disk lacks, a folder with a trailing `/`.
    private struct TakenOut {
        static let nothing = TakenOut(folders: [], removals: [], reportedPaths: [])

        let folders:       [Path]
        let removals:      [Path]
        let reportedPaths: [String]

        /// "5 files and 1 folder"; nil when nothing is taken out.
        var counts: String? {
            let folderCount = reportedPaths.filter { $0.hasSuffix("/") }.count
            return FilePlugin.countedTogether(files: reportedPaths.count - folderCount, folders: folderCount)
        }
    }

    /// The kind of what the server holds at `path`, a path named outright, when it holds
    /// it as pushed: a file with its bytes or a folder, pinned or not, and not a source
    /// already removed or a name the graph only asks for. Nil for a pattern, which names
    /// nothing outright.
    private static func heldKind(ofNamed path: Path, context: any CommandContext) throws -> EntryKind? {
        guard !path.string.contains("*"), !path.string.contains("?") else {
            return nil
        }
        let response: DaemonResponse
        do {
            response = try context.request(.list(fileSystem: .input, pattern: path.string)).0
        } catch let failure as ServerError where failure.isTheRequestsOwn {
            // A folder on the way that the graph does not hold: the path is not held either.
            return nil
        }
        guard case .list(let entries) = response else {
            return nil
        }
        let held = entries.first { entry in
            Path(entry.path) == path && (entry.status == .none || entry.status == .unreferenced)
        }
        return held?.kind
    }

    /// What a push sent, counted as the replies arrive.
    private struct PushTally {
        var files         = 0
        var folders       = 0
        var unchanged     = 0
        /// Whether each path was named as it went, which a short push does in place of a count.
        var namedEachPath = true

        var counts: String? { FilePlugin.countedTogether(files: files, folders: folders) }
    }

    /// The pushing half of `push`: the work list sent, each outcome named or counted into
    /// `tally`.
    private func push(_ work: [PushWork], notOnDisk: [String], tally: inout PushTally,
                      context: any CommandContext) throws {
        // A push of a whole project runs to thousands of files: name each one while the
        // list is short enough to read, and count them when it is not.
        let nameEachPath = work.count <= PathList.namedIndividually
        tally.namedEachPath = nameEachPath
        var files     = 0
        var folders   = 0
        var unchanged = 0
        defer {
            tally.files     = files
            tally.folders   = folders
            tally.unchanged = unchanged
        }

        defer { reportNotOnDisk(notOnDisk, namedIndividually: nameEachPath, context: context) }

        func report(_ entry: FileWildcardEntry, _ outcome: PushOutcome) {
            switch outcome {

            case .folder:
                folders += 1
                if nameEachPath {
                    context.outputMessage("Push folder: \(entry.path)")
                }

            case .file(let didChange):
                files += 1
                if !didChange {
                    unchanged += 1
                }
                if nameEachPath {
                    context.outputMessage("Push file: \(entry.path)\(didChange ? "" : " [no change]")")
                }

            // Counted with the files, whether it names a file or a folder: it is one entry
            // of a tree, as a file is.
            case .symbolicLink(let target, let didChange):
                files += 1
                if !didChange {
                    unchanged += 1
                }
                if nameEachPath {
                    context.outputMessage("Push link: \(entry.path) -> \(target)\(didChange ? "" : " [no change]")")
                }
            }
        }

        var batch    = PushBatch()
        var pipeline = PushPipeline()
        defer { pipeline.abandon() }

        // Counted as the push's last line counts: a link, to a file or a folder, is a file.
        let total = work.count { $0.entry.kind == .file || $0.entry.symbolicLinkTarget != nil }
        func showProgress() {
            context.showPushStatus(.pushing(recorded: files, total: total, bytesSent: pipeline.bytesRecorded))
        }
        showProgress()
        for item in work {
            switch item {
            case .held(let entry):
                batch.append(.decided(entry, Self.heldOutcome(of: entry)))
            case .send(let entry) where entry.kind == .file:
                batch.append(PushBatch.Step(reading: entry, under: context.baseDirectory))
            case .send(let entry):
                batch.append(.folder(entry))
            }
            if batch.isFull {
                try pipeline.send(&batch, context: context, report: report)
                showProgress()
            }
        }
        try pipeline.send(&batch, context: context, report: report)
        try pipeline.collectAll(context: context, report: report)
        showProgress()
    }

    /// What pushing one entry did, for the report the whole push makes at the end.
    private enum PushOutcome {
        case file(didChange: Bool)
        case symbolicLink(target: String, didChange: Bool)
        case folder
    }

    /// One entry of a push's work list: one to send, or one the server already holds as the
    /// disk has it, which is reported as a push that changed nothing and costs no request.
    private enum PushWork {
        case send(FileWildcardEntry)
        case held(FileWildcardEntry)

        var entry: FileWildcardEntry {
            switch self {
            case .send(let entry), .held(let entry): return entry
            }
        }
    }

    /// What a push reports for an entry it did not send: what it would have reported had
    /// the server answered that nothing changed.
    private static func heldOutcome(of entry: FileWildcardEntry) -> PushOutcome {
        if let target = entry.symbolicLinkTarget {
            return .symbolicLink(target: target, didChange: false)
        }
        switch entry.kind {
        case .file:   return .file(didChange: false)
        case .folder: return .folder
        }
    }

    /// A matched entry, plus everything pushing it implies, and what the server holds below
    /// it that the disk does not.
    ///
    /// A directory stands for itself and every file beneath it: a bare `push src` has no
    /// wildcard enumerating its contents, so without this it would create an empty folder.
    /// And for every folder beneath it that is a symbolic link pushed as one, since a push
    /// makes the other folders only on the way to a file, and a link is more than that
    /// (B-77).
    ///
    /// Only what differs is sent (B-132). The disk is folded as the engine folds what it
    /// holds (`FolderOnDisk`), and the server is asked for the roots of the folder and every
    /// folder below it — one request, whatever the tree's size. A subtree whose root agrees
    /// is held already, file for file, and nothing in it is sent; a folder whose root does
    /// not is asked for its children — one request for all such folders — and only a file
    /// whose hash, mode or link target differs, or that the server lacks, is sent. Where
    /// the server holds no folder at all, everything below is sent, as a push always did.
    ///
    /// What the server holds that a `.semelignore` leaves out is named apart from what the
    /// disk lacks (`leftOutHeld`), for the push to take it out: the file is the user's
    /// statement that it is not a source, as a new lock is about its folder.
    private func expand(_ entry: FileWildcardEntry, excluding isExcluded: (Path) -> Bool,
                        lister: ExternalFileSystemLister, context: any CommandContext) throws -> ExpandedEntry {

        guard case .folder = entry.kind else {
            return ExpandedEntry(work: [.send(entry)], notOnDisk: [], passedOver: [], leftOutHeld: [])
        }

        // The roots first, for the dot-named files each folder holds: a walk of the disk
        // leaves them out, and the server's roots fold them in (B-77 item 5).
        context.showPushStatus(.comparing)
        let heldRoots = try Self.heldRoots(below: entry.path, context: context)
        var hiddenFiles: [String: [String]] = [:]
        for held in heldRoots.values.sorted(by: { $0.path < $1.path }) where !held.hiddenFiles.isEmpty {
            hiddenFiles[held.path] = held.hiddenFiles
        }
        var passedOver: [String] = []
        let onDisk = FolderOnDisk.read(entry.path, under: context.baseDirectory, symbolicLinkTarget: entry.symbolicLinkTarget,
                                       hiddenFiles: hiddenFiles, excluding: isExcluded,
                                       onFilesRead: { read, total in
                                           context.showPushStatus(.reading(read: read, total: total))
                                       },
                                       onPassedOver: { path, reason in
                                           let named = path.isEmpty ? "." : path.string + (reason.isFolder ? "/" : "")
                                           passedOver.append("\(named) (\(reason.description))")
                                       })
        if let problem = onDisk.ignoreFileProblem {
            throw problem
        }

        // The folder itself: a link is always sent, since what it holds is compared in the
        // folder above it, which this push was not asked about; any other folder only when
        // the server does not hold it pinned. The base is no folder of `input:`'s: only what
        // is in it is pushed.
        var work: [PushWork] = []
        if !entry.path.isEmpty {
            let isHeld = entry.symbolicLinkTarget == nil && heldRoots[entry.path.string]?.isPinned == true
            work.append(isHeld ? .held(entry) : .send(entry))
        }

        var decisions: [String: FolderComparison] = [:]
        Self.compare(onDisk, with: heldRoots, into: &decisions)

        let compared = decisions.filter { $0.value == .compareChildren }.keys.sorted()
        if !compared.isEmpty {
            context.showPushStatus(.comparing)
        }
        let heldChildren = compared.isEmpty ? [:] : try Self.heldChildren(of: compared, context: context)

        var missing = Missing(leftOut: Set(onDisk.leftOut))
        Self.plan(onDisk, decisions: decisions, heldChildren: heldChildren, into: &work, missing: &missing)
        var leftOutHeld = missing.leftOutHeld
        var notOnDisk = missing.notOnDisk
        for folder in missing.holdingLeftOut {
            let found = try Self.leftOut(below: folder, lister: lister, context: context)
            leftOutHeld.append(contentsOf: found.leftOut)
            if found.keepsFolder {
                notOnDisk.append(folder.string + "/")
            }
        }
        return ExpandedEntry(work: work, notOnDisk: notOnDisk, passedOver: passedOver, leftOutHeld: leftOutHeld)
    }

    /// What a push does about one entry it matched: what it sends or finds held, what the
    /// server holds below it that the disk lacks, and what the disk holds that the walk
    /// passed over, each named as a person reads it.
    private struct ExpandedEntry {
        let work: [PushWork]
        let notOnDisk: [String]
        let passedOver: [String]
        /// What the server holds that a `.semelignore` leaves out, a folder with a trailing
        /// `/` and nothing below it named.
        let leftOutHeld: [String]
    }

    /// What the server holds below a folder that the disk's fold lacks, sorted out as the
    /// plan finds it.
    private struct Missing {
        /// The paths the walk left out by a `.semelignore` (`FolderOnDisk.leftOut`).
        let leftOut: Set<Path>
        /// Held, and gone from the disk: kept, and said to be.
        var notOnDisk: [String] = []
        /// Held, and left out by name: taken out.
        var leftOutHeld: [String] = []
        /// Held folders that are on disk with nothing a push sends, because something below
        /// them is left out: what the server holds below each is asked for and sorted out.
        var holdingLeftOut: [Path] = []

        /// Sorts out one held path the fold lacks.
        mutating func add(_ path: Path, isFolder: Bool) {
            let named = isFolder ? path.string + "/" : path.string
            if leftOut.contains(path) {
                leftOutHeld.append(named)
                return
            }
            if isFolder, leftOut.contains(where: { $0.count > path.count && $0.hasPrefix(path) }) {
                holdingLeftOut.append(path)
                return
            }
            notOnDisk.append(named)
        }
    }

    /// What the server holds below `folder` that a `.semelignore` leaves out, topmost paths
    /// only, a folder with a trailing `/` — or `folder` alone, when everything it holds is
    /// left out, so that nothing stays behind in `input:` that the disk's fold lacks.
    /// `keepsFolder` when some of it is not, which a push keeps as it keeps any path the
    /// disk lacks.
    private static func leftOut(below folder: Path, lister: ExternalFileSystemLister,
                                context: any CommandContext) throws -> (leftOut: [String], keepsFolder: Bool) {
        let held = try heldEntries(below: folder, context: context)
            .map { (path: Path($0.path), isFolder: $0.kind == .folder) }
            .sorted { $0.path.string < $1.path.string }
        var leftOutPaths: [Path] = []
        var named: [String] = []
        for entry in held {
            guard !leftOutPaths.contains(where: { entry.path.hasPrefix($0) }) else {
                continue
            }
            guard try lister.leftOut(entry.path, isFolder: entry.isFolder) != nil else {
                continue
            }
            leftOutPaths.append(entry.path)
            named.append(entry.isFolder ? entry.path.string + "/" : entry.path.string)
        }
        let everyFileLeftOut = held.allSatisfy { entry in
            entry.isFolder || leftOutPaths.contains { entry.path.hasPrefix($0) }
        }
        guard everyFileLeftOut, !named.isEmpty else {
            return (named, true)
        }
        return ([folder.string + "/"], false)
    }

    /// Every file and folder the server holds below `folder`, at any depth, as `put` and a
    /// mirror read them: a file with its bytes, a folder pinned or named by the graph.
    private static func heldEntries(below folder: Path, context: any CommandContext) throws -> [ListEntry] {
        var entries: [ListEntry] = []
        let last: DaemonResponse
        do {
            last = try context.request(.list(fileSystem: .input, pattern: (folder / WildcardPath.anyFolders).string)) { part in
                if case .list(let partEntries) = part {
                    entries.append(contentsOf: partEntries)
                }
            }.0
        } catch let failure as ServerError where failure.isTheRequestsOwn {
            return []
        }
        if case .list(let lastEntries) = last {
            entries.append(contentsOf: lastEntries)
        }
        return entries.filter { $0.status == .none || $0.status == .unreferenced }
    }

    /// The path a push names outright, when a `.semelignore` leaves it out: the pattern
    /// that does. Nil for a wildcard, which matches only what is there.
    private static func leftOut(named path: Path, lister: ExternalFileSystemLister) throws -> PushIgnoreMatch? {
        guard !path.containsWildcard else {
            return nil
        }
        var isDirectory: ObjCBool = false
        let absolute = (lister.rootDirectoryPath as NSString).appendingPathComponent(path.string)
        let isFolder = FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory) && isDirectory.boolValue
        return try lister.leftOut(path, isFolder: isFolder)
    }

    /// What a push takes out because a `.semelignore` leaves it out: each path named, a
    /// folder with a trailing `/`, once.
    ///
    /// ISSUE: a name holding `*` or `?` is left alone, since `rm` reads its argument as a
    /// wildcard and would take its siblings too; it stays in `input:` until it is removed
    /// by hand.
    private static func leftOut(_ named: [String]) -> TakenOut {
        var removals: [Path] = []
        var reported: [String] = []
        for path in named where !reported.contains(path) && !path.contains("*") && !path.contains("?") {
            removals.append(Path(path.hasSuffix("/") ? String(path.dropLast()) : path))
            reported.append(path)
        }
        return TakenOut(folders: [], removals: removals, reportedPaths: reported)
    }

    /// What a push does with one folder on disk, decided from its root before any child of
    /// it is looked at.
    enum FolderComparison: Equatable {
        /// The server holds no folder here: everything below is sent.
        case absent
        /// The server holds it pinned under the same root: nothing below is sent.
        case held
        /// The roots differ, or the server cannot vouch for its own: the children are
        /// compared one by one, and the subfolders by their own roots.
        case compareChildren
        /// As `compareChildren`, for a folder the server holds unpinned: pushed first, to
        /// pin it as a push always leaves a folder.
        case compareChildrenAndPin
    }

    /// Decides every folder from the top down, stopping at a root that agrees or a folder
    /// the server lacks: what is below either is decided by it.
    static func compare(_ folder: FolderOnDisk, with heldRoots: [String: HeldFolderRoot],
                                into decisions: inout [String: FolderComparison]) {
        guard let held = heldRoots[folder.path.string] else {
            decisions[folder.path.string] = .absent
            return
        }
        if held.isPinned, let root = held.contentRoot, root == folder.contentRoot {
            decisions[folder.path.string] = .held
            return
        }
        decisions[folder.path.string] = held.isPinned ? .compareChildren : .compareChildrenAndPin
        for case .folder(let subfolder) in folder.children {
            compare(subfolder, with: heldRoots, into: &decisions)
        }
    }

    /// The work below `folder`, in the order a push has always sent it — what is directly
    /// in a folder by name, then each subfolder's — so that a push that sends everything
    /// sends it exactly as before (`FolderOnDisk.entriesToPush`).
    private static func plan(_ folder: FolderOnDisk, decisions: [String: FolderComparison],
                             heldChildren: [String: [String: HeldChild]],
                             into work: inout [PushWork], missing: inout Missing) {
        let decision = decisions[folder.path.string] ?? .absent
        switch decision {
        case .absent:
            work.append(contentsOf: folder.entriesToPush.map(PushWork.send))
            return
        case .held:
            work.append(contentsOf: folder.entriesToPush.map(PushWork.held))
            return
        case .compareChildren, .compareChildrenAndPin:
            break
        }

        // A folder the server has taken away since it answered is one it lacks.
        let held = heldChildren[folder.path.string] ?? [:]
        var onDiskNames = Set<String>()

        for child in folder.children {
            switch child {
            case .file(let file):
                let name = file.path.lastComponent ?? ""
                onDiskNames.insert(name)
                work.append(isHeld(file, as: held[name]) ? .held(file.entry) : .send(file.entry))

            case .folder(let subfolder):
                let name = subfolder.path.lastComponent ?? ""
                onDiskNames.insert(name)
                guard let linkEntry = subfolder.linkEntry else {
                    continue
                }
                let heldLink = held[name]
                let isHeldLink = heldLink?.kind == .folder && heldLink?.isPinned == true
                              && heldLink?.symbolicLinkTarget == linkEntry.symbolicLinkTarget
                work.append(isHeldLink ? .held(linkEntry) : .send(linkEntry))
            }
        }

        // What a push leaves and the disk no longer has: a file holding a value, a folder
        // pinned. A push only adds, so these stay; a name the graph merely asks for is not
        // the user's to be told about. What a `.semelignore` leaves out is sorted apart.
        for (name, child) in held.sorted(by: { $0.key < $1.key }) where child.isPinned && !onDiskNames.contains(name) {
            missing.add(folder.path / name, isFolder: child.kind == .folder)
        }

        for case .folder(let subfolder) in folder.children {
            if subfolder.symbolicLinkTarget == nil, decisions[subfolder.path.string] == .compareChildrenAndPin {
                work.append(.send(FileWildcardEntry(path: subfolder.path, kind: .folder, state: nil, isUnreferenced: false)))
            }
            plan(subfolder, decisions: decisions, heldChildren: heldChildren, into: &work, missing: &missing)
        }
    }

    /// The work with each file the push matched one by one — by a wildcard, or by name —
    /// marked held when the server holds it as the disk has it, so it costs no request
    /// (B-170).
    ///
    /// A folder's push compares by roots (`expand`). A matched file brings no folder of
    /// its own, so it is compared with the children of the folder it is in, asked for in
    /// one request for all such folders. Only a file the server holds with a value is read
    /// to compare; a name it lacks is sent unread, as before.
    ///
    /// A push of no more files than one request carries sends them as they are: asking
    /// would cost the round trip that the answer saves.
    private static func sparingHeld(_ matchedFiles: Set<String>, in work: [PushWork],
                                    context: any CommandContext) throws -> [PushWork] {
        let toCompare = work.indices.filter { index in
            guard case .send(let entry) = work[index] else {
                return false
            }
            return entry.kind == .file && matchedFiles.contains(entry.path.string)
        }
        guard toCompare.count > filesPerRequest else {
            return work
        }

        func folder(of path: Path) -> String {
            (path.deletingLastComponent ?? .empty).string
        }
        context.showPushStatus(.comparing)
        let parentFolders = Set(toCompare.map { folder(of: work[$0].entry.path) }).sorted()
        let heldChildren = try heldChildren(of: parentFolders, context: context)
        func held(_ path: Path) -> HeldChild? {
            heldChildren[folder(of: path)]?[path.lastComponent ?? ""]
        }

        let worthReading = toCompare.filter { index in
            guard let child = held(work[index].entry.path) else {
                return false
            }
            return child.kind == .file && child.contentHash != nil
        }
        let onDisk = FileOnDisk.read(worthReading.map { work[$0].entry }, under: context.baseDirectory) { read, total in
            context.showPushStatus(.reading(read: read, total: total))
        }

        var result = work
        for (index, file) in zip(worthReading, onDisk) where isHeld(file, as: held(file.path)) {
            result[index] = .held(file.entry)
        }
        return result
    }

    /// Whether the server holds `file` as the disk has it: the same bytes, mode and link.
    private static func isHeld(_ file: FileOnDisk, as held: HeldChild?) -> Bool {
        guard let held, held.kind == .file, let heldHash = held.contentHash,
              held.mode == file.mode, held.symbolicLinkTarget == file.symbolicLinkTarget else {
            return false
        }
        // A link's bytes are what it names, which the fold does not read: read them only
        // here, where its folder's root has already said something below it differs.
        let hash = file.symbolicLinkTarget == nil ? file.contentHash : file.contentHashFollowingLinks()
        return hash == heldHash
    }

    /// The roots the server holds for `path` and every folder below it, by path. None when
    /// the server does not answer with roots, which is read as a server holding nothing:
    /// everything is then sent, as a push always did.
    static func heldRoots(below path: Path, context: any CommandContext) throws -> [String: HeldFolderRoot] {
        let (response, body) = try context.request(.contentRoots(path: path.string))
        guard case .contentRoots = response, let body else {
            return [:]
        }
        let roots = try MessageCoder.decode([HeldFolderRoot].self, from: body)
        return Dictionary(roots.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The children the server holds in each folder at `paths`, by folder path and then by
    /// name.
    static func heldChildren(of paths: [String], context: any CommandContext) throws -> [String: [String: HeldChild]] {
        let (response, body) = try context.request(.folderChildren(paths: paths))
        guard case .folderChildren = response, let body else {
            return [:]
        }
        var result: [String: [String: HeldChild]] = [:]
        for folder in try MessageCoder.decode([HeldFolder].self, from: body) {
            result[folder.path] = Dictionary(folder.children.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return result
    }

    /// Says what the server holds that the disk does not. Not an error: `push` only adds,
    /// and a file deleted on disk stays in the graph until `rm` takes it — which is worth
    /// saying, since a build goes on reading it.
    private func reportNotOnDisk(_ paths: [String], namedIndividually: Bool, context: any CommandContext) {
        guard !paths.isEmpty else {
            return
        }
        guard !namedIndividually || paths.count > PathList.namedIndividually else {
            paths.forEach { context.outputMessage("Not on disk, kept: \($0) (push only adds; rm removes it)") }
            return
        }
        let folders = paths.filter { $0.hasSuffix("/") }.count
        guard let counts = Self.countedTogether(files: paths.count - folders, folders: folders) else {
            return
        }
        context.outputMessage("Not on disk, kept: \(counts) (push only adds; rm removes them): \(Self.named(paths))")
    }

    /// How many files one push request carries, and how many of their bytes, past which the
    /// next file starts another: enough that the round trip is a small part of each file's
    /// cost, few enough that one push does not hold the server's queue, which every client
    /// takes turns on, for long at a time. The file that reaches either limit closes its
    /// request, however large it is; the frame's own limit is far above both.
    static let filesPerRequest = 64
    static let bytesPerRequest = 8 << 20

    /// How many of a push's batches may be on their way to the server at once. While the
    /// server records one, the client reads the next from disk and sends it and the server
    /// hashes it, so the queue that records them finds the next batch waiting rather than
    /// waiting for it. Measured on a cold push of 4,537 files (`BACKLOG.md`, Performance,
    /// 2026-10-04): one is barely better than none, because the next batch is read but
    /// still hashed after the one before is recorded; two takes the push from 4.0 s to
    /// 3.4 s; three is no faster than two and holds another 8 MB in flight.
    static let batchesInFlight = 2

    /// What a push sends, gathered into batches and kept in flight (`batchesInFlight`), and
    /// each batch's replies collected in the order the batches were sent. The server
    /// handles a connection's requests in arrival order, so the replies say what they would
    /// have said had the push waited for each; and a batch is reported only when it is
    /// collected, so the report keeps the work list's order however far ahead the sending
    /// has got.
    private struct PushPipeline {

        /// Oldest first.
        private var inFlight: [SentBatch] = []

        /// The bytes of every file in the batches collected so far: what the server has
        /// answered for.
        private(set) var bytesRecorded = 0

        /// Sends what `batch` has gathered and leaves it empty, collecting the oldest batch
        /// first when as many as may be are already out.
        mutating func send(_ batch: inout PushBatch, context: any CommandContext,
                           report: (FileWildcardEntry, PushOutcome) -> Void) throws {
            guard !batch.isEmpty else {
                return
            }
            while inFlight.count >= FilePlugin.batchesInFlight {
                try collectOldest(context: context, report: report)
            }
            let gathered = batch
            batch = PushBatch()
            inFlight.append(try gathered.send(context: context))
        }

        /// Collects every batch still out, in order.
        mutating func collectAll(context: any CommandContext, report: (FileWildcardEntry, PushOutcome) -> Void) throws {
            while !inFlight.isEmpty {
                try collectOldest(context: context, report: report)
            }
        }

        /// Waits out every reply still to come and drops it: what a push that stopped on a
        /// failure leaves behind, so that nothing it sent is still being answered when the
        /// next command's requests go out — the batch's end among them.
        mutating func abandon() {
            for sent in inFlight {
                sent.waitForReplies()
            }
            inFlight = []
        }

        private mutating func collectOldest(context: any CommandContext,
                                            report: (FileWildcardEntry, PushOutcome) -> Void) throws {
            let oldest = inFlight.removeFirst()
            try oldest.report(context: context, report: report)
            bytesRecorded += oldest.bytesSent
        }
    }

    /// The files a push sends, gathered into one request (`pushFiles`) rather than one
    /// each: a request per file is a round trip per file, and the server hashes and stores
    /// the files of one request on every core before its one queue records them. What
    /// stands between them in the work list — an entry already held, a file that could not
    /// be read — waits in here too, so the report keeps the work list's order. A folder or
    /// a link is a request of its own and closes the batch, so the requests leave in the
    /// work list's order.
    private struct PushBatch {

        enum Step {
            /// Reported as it is, with no request.
            case decided(FileWildcardEntry, PushOutcome)
            /// Listed a moment ago and deleted or made unreadable since: reported, and the
            /// push goes on, as for a file the server refuses.
            case unreadable(message: String)
            case file(FileWildcardEntry, PushedContent)
            /// Just the folder. Its contents are separate entries in the work list, put
            /// there by `expand`, so that a file reachable both directly and through its
            /// folder is still pushed once.
            case folder(FileWildcardEntry)

            init(reading entry: FileWildcardEntry, under baseDirectory: String) {
                let absolutePath = (baseDirectory as NSString).appendingPathComponent(entry.path.string)
                do {
                    self = .file(entry, try PushedContent(ofFileAt: absolutePath, listedAs: entry))
                } catch {
                    self = .unreadable(message: "push: \(entry.path): \(error.localizedDescription)")
                }
            }
        }

        private var steps: [Step] = []
        private var fileCount = 0
        private var byteCount = 0
        /// A link or a folder is a request of its own, after the batch's files.
        private var endsWithOwnRequest = false

        var isEmpty: Bool { steps.isEmpty }

        var isFull: Bool {
            endsWithOwnRequest || fileCount >= FilePlugin.filesPerRequest || byteCount >= FilePlugin.bytesPerRequest
        }

        mutating func append(_ step: Step) {
            steps.append(step)
            switch step {
            case .decided, .unreadable:
                return
            case .folder:
                endsWithOwnRequest = true
            case .file(_, let content):
                guard content.symbolicLinkTarget == nil else {
                    endsWithOwnRequest = true
                    return
                }
                fileCount += 1
                byteCount += content.bytes.count
            }
        }

        /// Sends the batch's requests without waiting for their replies: its files as one,
        /// then the link or folder that closed it.
        func send(context: any CommandContext) throws -> SentBatch {
            let files = steps.compactMap { step -> (entry: FileWildcardEntry, content: PushedContent)? in
                guard case .file(let entry, let content) = step, content.symbolicLinkTarget == nil else {
                    return nil
                }
                return (entry, content)
            }
            let filesReply = try SentBatch.FilesReply(sending: files, context: context)

            let sent = try steps.map { step -> SentBatch.Step in
                switch step {
                case .decided(let entry, let outcome):
                    return .decided(entry, outcome)
                case .unreadable(let message):
                    return .unreadable(message: message)
                case .folder(let entry):
                    guard let target = entry.symbolicLinkTarget else {
                        return .folder(entry, reply: try context.requestWithoutWaiting(.pushFolder(path: entry.path.string)))
                    }
                    let request = DaemonRequest.pushSymbolicLink(path: entry.path.string, target: target, referent: .folder)
                    return .link(entry, target: target, reply: try context.requestWithoutWaiting(request))
                case .file(let entry, let content):
                    guard let target = content.symbolicLinkTarget else {
                        return .file(entry)
                    }
                    let request = DaemonRequest.pushSymbolicLink(path: entry.path.string, target: target,
                                                                 referent: .file(mode: content.mode))
                    return .link(entry, target: target,
                                 reply: try context.requestWithoutWaiting(request, body: content.bytes))
                }
            }
            let bytesSent = steps.reduce(0) { total, step in
                guard case .file(_, let content) = step else {
                    return total
                }
                return total + content.bytes.count
            }
            return SentBatch(steps: sent, filesReply: filesReply, bytesSent: bytesSent)
        }
    }

    /// A batch on its way: its requests sent, its replies still to collect.
    private struct SentBatch {

        enum Step {
            case decided(FileWildcardEntry, PushOutcome)
            case unreadable(message: String)
            /// Answered, in turn, by the batch's `filesReply`.
            case file(FileWildcardEntry)
            case link(FileWildcardEntry, target: String, reply: PendingDaemonReply)
            case folder(FileWildcardEntry, reply: PendingDaemonReply)
        }

        /// The one request for the batch's plain files. One file goes as `pushFile`, which
        /// is all a batch of one needs; several as `pushFiles`.
        enum FilesReply {
            case none
            case one(PendingDaemonReply)
            case several(PendingDaemonReply, count: Int)

            init(sending files: [(entry: FileWildcardEntry, content: PushedContent)], context: any CommandContext) throws {
                guard files.count > 1 else {
                    guard let file = files.first else {
                        self = .none
                        return
                    }
                    let request = DaemonRequest.pushFile(path: file.entry.path.string, mode: file.content.mode)
                    self = .one(try context.requestWithoutWaiting(request, body: file.content.bytes))
                    return
                }
                let headers = files.map {
                    PushedFileHeader(path: $0.entry.path.string, mode: $0.content.mode, length: $0.content.bytes.count)
                }
                let body = PushedFiles.body(joining: files.map(\.content.bytes))
                self = .several(try context.requestWithoutWaiting(.pushFiles(files: headers), body: body),
                                count: files.count)
            }

            /// What became of each file, in order; nil for one the reply did not answer as a
            /// push, which is skipped unreported.
            func outcomes() throws -> [PushedFileOutcome?] {
                switch self {
                case .none:
                    return []
                case .one(let pending):
                    do {
                        guard case .pushFile(let didChange) = try pending.reply().0 else {
                            return [nil]
                        }
                        return [.stored(didChange: didChange)]
                    } catch let failure as ServerError where failure.isTheRequestsOwn {
                        return [.failed(error: failure.response)]
                    }
                case .several(let pending, let count):
                    let reply: DaemonResponse
                    do {
                        reply = try pending.reply().0
                    } catch let failure as ServerError where failure.isTheRequestsOwn {
                        return Array(repeating: .failed(error: failure.response), count: count)
                    }
                    guard case .pushFiles(let outcomes) = reply, outcomes.count == count else {
                        return Array(repeating: nil, count: count)
                    }
                    return outcomes
                }
            }

            fileprivate var pending: PendingDaemonReply? {
                switch self {
                case .none:                        return nil
                case .one(let pending):            return pending
                case .several(let pending, _):     return pending
                }
            }
        }

        let steps: [Step]
        let filesReply: FilesReply
        /// The bytes of the batch's files and links, for the push's status line.
        let bytesSent: Int

        /// Collects the batch's replies and reports every step in order. A failure that is
        /// the server's rather than one entry's stops the push.
        func report(context: any CommandContext, report: (FileWildcardEntry, PushOutcome) -> Void) throws {
            var outcomes = try filesReply.outcomes()[...]
            for step in steps {
                switch step {
                case .decided(let entry, let outcome):
                    report(entry, outcome)
                case .unreadable(let message):
                    context.outputError(message)
                case .file(let entry):
                    try Self.report(outcomes.popFirst() ?? nil, of: entry, context: context, report: report)
                case .link(let entry, let target, let pending):
                    try Self.reportOwnRequest(of: entry, context: context) {
                        guard case .pushFile(let didChange) = try pending.reply().0 else {
                            return
                        }
                        report(entry, .symbolicLink(target: target, didChange: didChange))
                    }
                case .folder(let entry, let pending):
                    try Self.reportOwnRequest(of: entry, context: context) {
                        _ = try pending.reply()
                        report(entry, .folder)
                    }
                }
            }
        }

        /// Blocks until every reply has come, and drops them.
        func waitForReplies() {
            var pendings = [filesReply.pending].compactMap { $0 }
            for step in steps {
                switch step {
                case .link(_, _, let pending), .folder(_, let pending):
                    pendings.append(pending)
                case .decided, .unreadable, .file:
                    break
                }
            }
            for pending in pendings {
                _ = try? pending.reply()
            }
        }

        /// One file's outcome, said as a push says it; a failure that is not the file's own
        /// is thrown.
        private static func report(_ outcome: PushedFileOutcome?, of entry: FileWildcardEntry, context: any CommandContext,
                                   report: (FileWildcardEntry, PushOutcome) -> Void) throws {
            switch outcome {
            case .stored(let didChange):
                report(entry, .file(didChange: didChange))
            case .failed(let error):
                let failure = ServerError(response: error)
                guard failure.isTheRequestsOwn else {
                    throw failure
                }
                context.outputError("push: \(entry.path): \(failure)")
            case nil:
                break
            }
        }

        /// A link or a folder the server could not store is reported by its path and the
        /// push goes on to the next entry, as for a file that cannot be read: one entry the
        /// graph refused says nothing about the rest (B-130).
        private static func reportOwnRequest(of entry: FileWildcardEntry, context: any CommandContext,
                                             _ collect: () throws -> Void) throws {
            do {
                try collect()
            } catch let failure as ServerError where failure.isTheRequestsOwn {
                context.outputError("push: \(entry.path): \(failure)")
            }
        }
    }

    // MARK: - rm

    /// Several paths are one removal: one batch and one report, as several paths are one
    /// push. A path that matches nothing is reported and the rest are removed.
    private func handleRemove(pathsOrWildcards: [String], context: any CommandContext) throws {
        let base = context.currentDirectoryPath

        // One batch around the removal, as a push takes around its files: the server
        // unpins and marks as it walks the matches, and without a batch the engine drains
        // against a tree the walk is still taking apart.
        try context.inBatchOfItsOwn {
            try remove(pathsOrWildcards, under: base, context: context)
        }
    }

    /// The removing half of `rm`: each pattern sent, the removal reported.
    ///
    /// `reportsRemoval` off leaves the count and the paths to a caller that said them
    /// already; a pattern that matched nothing is still an error.
    private func remove(_ pathsOrWildcards: [String], under base: Path, reportsRemoval: Bool = true,
                        context: any CommandContext) throws {
        // The reply to a removal of a whole tree streams (B-137): each part is counted as it
        // comes and says how far the removal has got, and no more paths are kept than the
        // report can name.
        var removal = RemovalTally()
        for pathOrWildcard in pathsOrWildcards {
            // As `cd` and `cp` read a path: `.` and `..` folded, a leading `/` the root. The
            // root itself is not removed: an empty pattern is not a removal anyone typed.
            let fullPattern = context.resolve(pathOrWildcard, relativeTo: base)
            guard !fullPattern.isEmpty else {
                context.outputError("rm: \(pathOrWildcard): the root is not removed; `rm '*'` removes what it holds")
                continue
            }
            let takenBefore = removal.count
            let (last, _) = try context.request(.remove(pattern: fullPattern.string)) { part in
                guard case .remove(let files, let folders) = part else {
                    return
                }
                removal.add(files: files, folders: folders)
                if reportsRemoval, let counts = Self.countedTogether(files: removal.fileCount, folders: removal.folderCount) {
                    context.outputMessage("Removing: \(counts) so far")
                }
            }
            guard case .remove(let files, let folders) = last else {
                continue
            }
            removal.add(files: files, folders: folders)
            if removal.count == takenBefore {
                context.outputError("rm: \(pathOrWildcard): no such file or directory")
            }
        }
        guard reportsRemoval, !removal.isEmpty else {
            return
        }

        // Naming the folders it took is also how a removal says which it did *not*: `*`
        // matches within one segment and `*.*` needs a literal dot, as in a shell, so a
        // pattern can take every file of a folder and leave the folder standing, and the
        // report then names files and no folder.
        reportRemoval(removal, context: context)
    }

    /// What one `rm` took, gathered part by part: how many of each kind, and the first
    /// paths of each, as many as a report ever names. A removal of a whole tree is
    /// counted, never held.
    struct RemovalTally {
        private(set) var fileCount   = 0
        private(set) var folderCount = 0
        private(set) var firstFiles:   [String] = []
        private(set) var firstFolders: [String] = []

        var count:   Int  { fileCount + folderCount }
        var isEmpty: Bool { fileCount + folderCount == 0 }

        mutating func add(files: [String], folders: [String]) {
            fileCount   += files.count
            folderCount += folders.count
            firstFiles.append(contentsOf: files.prefix(PathList.namedIndividually - firstFiles.count))
            firstFolders.append(contentsOf: folders.prefix(PathList.namedIndividually - firstFolders.count))
        }
    }

    // MARK: - Reporting what a verb touched

    /// What `rm` says when it succeeds: a line per path while the list is short enough to
    /// read, and a count once it is not — the folders first, since a folder is the shape of
    /// what happened and the files are what fill the screen.
    private func reportRemoval(_ removal: RemovalTally, context: any CommandContext) {
        guard removal.count > PathList.namedIndividually else {
            removal.firstFolders.forEach { context.outputMessage("Removed folder: \($0)") }
            removal.firstFiles.forEach { context.outputMessage("Removed file: \($0)") }
            return
        }
        guard let counts = Self.countedTogether(files: removal.fileCount, folders: removal.folderCount) else {
            return
        }

        var line = "Removed \(counts)"
        if removal.folderCount > 0 {
            line += ": \(Self.named(removal.firstFolders, of: removal.folderCount))"
        }
        context.outputMessage(line)
    }

    /// "12 files and 3 folders", leaving out whichever of the two is none, and nothing at
    /// all when both are.
    private static func countedTogether(files: Int, folders: Int) -> String? {
        var parts: [String] = []
        if files > 0 {
            parts.append(counted(files, "file"))
        }
        if folders > 0 {
            parts.append(counted(folders, "folder"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    /// Names paths up to the count a short list prints in full, and says how many it left
    /// out: a wildcard can match folders by the hundred, and a line naming all of them is
    /// the wall of text the count exists to replace.
    private static func named(_ paths: [String]) -> String {
        named(Array(paths.prefix(PathList.namedIndividually)), of: paths.count)
    }

    /// The same, for a list of which only the first paths were kept: `total` is how many
    /// there were.
    private static func named(_ firstPaths: [String], of total: Int) -> String {
        let named = firstPaths.prefix(PathList.namedIndividually)
        let rest  = total - named.count
        return named.joined(separator: ", ") + (rest > 0 ? ", and \(rest) more" : "")
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    // MARK: - cp

    private func handleCopy(folder: FileSystemForCommand?, pathOrWildcard: String,
                            destinationPath: String?, context: any CommandContext) throws {
        // An explicit -i/-o names a file system the current directory does not belong
        // to, so the source pattern is root-relative in that case (same rule as `ls`).
        let targetFS   = folder ?? context.currentFileSystem
        let base: Path = folder != nil ? .empty : context.currentDirectoryPath

        // `resolve` folds away "." and "..", and treats a leading "/" as the root of
        // the internal file system.
        let fullPattern = context.resolve(pathOrWildcard, relativeTo: base)

        // The destination is an external OS path, so it follows the same rules as every
        // other external path the user types: "~" expands, relative is relative to the
        // process working directory.
        let externalDest = ExternalPathSanitizer.expandPartialPath(destinationPath ?? ".")

        guard case .list(let entries) = try context.request(.list(fileSystem: targetFS.kind, pattern: fullPattern.string)).0 else {
            return
        }

        guard !entries.isEmpty else {
            context.outputError("cp: \(pathOrWildcard): no such file or directory")
            return
        }

        for entry in entries where entry.kind == .file {
            do {
                try copyOneFile(entry, from: targetFS, destinationPath: externalDest, context: context)
            } catch {
                context.outputError("cp: \(entry.path): \(error)")
            }
        }
    }

    private func copyOneFile(_ entry: ListEntry, from fileSystem: FileSystemForCommand,
                             destinationPath: String, context: any CommandContext) throws {
        let (response, body) = try context.request(.fetch(fileSystem: fileSystem.kind, path: entry.path))

        let path      = Path(entry.path)
        let finalPath = destinationPath + "/" + (path.lastComponent ?? path.string)
        switch response {
        case .fetch(let mode):
            try (body ?? Data()).write(to: URL(fileURLWithPath: finalPath))
            chmod(finalPath, mode_t(mode))
            context.outputMessage("File written: \(finalPath)")
        case .symbolicLink(let target):
            try Self.writeSymbolicLink(at: finalPath, target: target)
            context.outputMessage("Link written: \(finalPath) -> \(target)")
        default:
            context.outputError("File \(entry.path) has no content")
        }
    }

    /// A link at `path` to `target`, replacing whatever is there — a file, a folder an
    /// earlier export left, another link — without following it.
    private static func writeSymbolicLink(at path: String, target: String) throws {
        try removeWithoutFollowing(path)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
    }

    /// Removes what is at `path`, a link itself and never what it names. `attributesOfItem`
    /// does not follow a link, where `fileExists` would, and would miss one naming nothing.
    private static func removeWithoutFollowing(_ path: String) throws {
        guard (try? FileManager.default.attributesOfItem(atPath: path)) != nil else {
            return
        }
        try FileManager.default.removeItem(atPath: path)
    }

    // MARK: - export

    /// `export <folder> --into <dir>`: every file under `<folder>` of the output file system
    /// — the products the builders there published — lands in `<dir>`, keeping the tree
    /// below `<folder>`. `cp -o` does one file at a time; this is the last step of the
    /// clone-to-build loop, so it takes the folder the build took.
    private func handleExport(tokens: [String], context: any CommandContext) throws {
        var folderToken: String?
        var destination: String?
        var index = 0
        while index < tokens.count {
            switch tokens[index] {
            case "--into":
                guard index + 1 < tokens.count else {
                    throw CommandParserError.missingArgument(command: "export", expected: "--into <dir>")
                }
                destination = tokens[index + 1]
                index += 2
            default:
                guard folderToken == nil else {
                    throw CommandParserError.tooManyArguments(command: "export")
                }
                folderToken = tokens[index]
                index += 1
            }
        }
        guard let folderToken, let destination else {
            throw CommandParserError.missingArgument(command: "export", expected: "<folder> --into <dir>")
        }

        guard let exported = try Self.exportFiles(folderToken: folderToken, destination: destination,
                                                  skippingWithoutValue: false, context: context) else {
            return
        }
        let externalDest = ExternalPathSanitizer.expandPartialPath(destination)
        context.outputMessage("Exported \(exported) file\(exported == 1 ? "" : "s") into \(externalDest)")
    }

    /// Writes every file under `<folderToken>` of the output file system into
    /// `destination`, keeping the tree below the folder, and answers how many it wrote —
    /// nil when there was nothing to export, which it reports. With
    /// `skippingWithoutValue`, a product that has no value is passed over rather than
    /// reported: what a build with errors exports into a folder the reader named, whose
    /// report already says which products have none. With `selection`, only the products
    /// it names — paths from the root, a folder standing for every product below it — are
    /// written, each where the whole export would write it: the monitor's export of what a
    /// person selected (B-150).
    static func exportFiles(folderToken: String, destination: String, skippingWithoutValue: Bool,
                            selecting selection: Set<String>? = nil, context: any CommandContext) throws -> Int? {
        // The folder is a path in the output file system, from its root — the same folder
        // `build` took, which named the input tree the products mirror.
        // `.` is the root itself, which is always there and which a listing cannot name:
        // every product, as a watcher of the whole base exports them (B-126).
        let folderPath = context.resolve(folderToken, relativeTo: .empty)
        if !folderPath.isEmpty {
            guard case .list(let folderMatches) = try context.request(.list(fileSystem: .output,
                                                                            pattern: folderPath.string)).0 else {
                return nil
            }
            guard folderMatches.count == 1, folderMatches[0].kind == .folder else {
                context.outputError("export: \(folderToken): no such folder in the output file system")
                return nil
            }
        }

        let treePattern = (folderPath / Path("**/*")).string
        guard case .list(let matches) = try context.request(.list(fileSystem: .output,
                                                                  pattern: treePattern)).0 else {
            return nil
        }
        // A product with a value is listed as there, or as one nothing reads: products are
        // read by nothing in the graph.
        let files = matches.filter { entry in
            guard entry.kind == .file,
                  !skippingWithoutValue || entry.status == .none || entry.status == .unreferenced else {
                return false
            }
            guard let selection else {
                return true
            }
            return Self.isSelected(entry.path, by: selection)
        }
        guard !files.isEmpty else {
            if !skippingWithoutValue {
                context.outputError("export: \(folderToken): nothing to export")
            }
            return skippingWithoutValue ? 0 : nil
        }

        let externalDest = ExternalPathSanitizer.expandPartialPath(destination)
        var exported = 0
        for entry in files {
            do {
                if try exportOneFile(entry, below: folderPath, destinationPath: externalDest, context: context) {
                    exported += 1
                }
            } catch {
                // A product nothing has built yet has no content, and the server says so.
                // Report it and carry on, exactly as `cp` does.
                context.outputError("export: \(entry.path): \(error)")
            }
        }
        return exported
    }

    /// Whether `path` is one of `selection`, or lies below a folder that is.
    private static func isSelected(_ path: String, by selection: Set<String>) -> Bool {
        var folder = Path(path)
        while true {
            if selection.contains(folder.string) {
                return true
            }
            guard let parent = folder.deletingLastComponent, !parent.isEmpty else {
                return false
            }
            folder = parent
        }
    }

    /// Writes one exported file or link below `destinationPath`, at the place it holds
    /// below `folderPath`, creating the directories on the way. Returns whether it was
    /// written.
    private static func exportOneFile(_ entry: ListEntry, below folderPath: Path,
                                      destinationPath: String, context: any CommandContext) throws -> Bool {
        let (response, body) = try context.request(.fetch(fileSystem: .output, path: entry.path))

        let relative  = Path(entry.path).relative(to: folderPath)?.string ?? entry.path
        let finalPath = destinationPath + "/" + relative

        switch response {
        case .fetch(let mode):
            try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: finalPath).deletingLastPathComponent(),
                    withIntermediateDirectories: true)
            // What an earlier export left is replaced, whatever mode it was left with: a
            // vendored resource arrives read-only and leaves read-only (B-108), and a write
            // over it would be refused, so a second `build --into` the same folder failed on
            // every such file (B-125).
            try Self.removeWithoutFollowing(finalPath)
            try (body ?? Data()).write(to: URL(fileURLWithPath: finalPath))
            chmod(finalPath, mode_t(mode))
            return true

        // A link is written as the link: a versioned framework's `Versions/Current` and the
        // links at its top are what makes its signature verify (B-77). No mode: a link's is
        // not read.
        case .symbolicLink(let target):
            try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: finalPath).deletingLastPathComponent(),
                    withIntermediateDirectories: true)
            try Self.writeSymbolicLink(at: finalPath, target: target)
            return true

        default:
            context.outputError("export: \(entry.path): not a file")
            return false
        }
    }
}
