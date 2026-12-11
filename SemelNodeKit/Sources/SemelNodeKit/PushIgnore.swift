// PushIgnore.swift
// SemelNodeKit
//
// `.semelignore`: the paths a project tells a push to leave out. A walk of the disk takes
// everything below the folder it is asked for but dot-named names, so a tree that keeps
// large files no build reads — a release's symbol maps, a recording, a cache a tool writes
// beside its sources — has them hashed and stored by every engine it is pushed to, and a
// push only adds, so they stay. The rules here are what `ExternalFileSystemLister` applies
// as it lists a folder, and so what every reader of the disk that lists through it agrees
// on: a push's walk and fold (`FolderOnDisk`), a wildcard's match, `semel-watch`'s view of
// what exists, and the fold `prepare` records in a lock.
//
// Not `.gitignore`. A project ignores in Git exactly the files a build must not commit but
// often must read: vendored copies `prepare` writes, generated sources, a local settings
// file. Leaving those out of `input:` would break the build that needs them, so what a push
// leaves out is said in a file of Semel's own, by the person who knows the build.

import Foundation

public enum PushIgnore {

    /// The file's name. Listed by a walk although it is dot-named: it is pushed, as any
    /// source is, so the rules travel with the tree and a change to them is a change a
    /// watcher sees.
    public static let fileName = ".semelignore"
}

// MARK: - One pattern

/// One pattern line of a `.semelignore`, read strictly: a small subset of `.gitignore`'s
/// syntax, and every line outside it refused by name rather than read some other way.
///
/// - `*` stands for any run of characters within one name, dot-names included.
/// - `**` as a whole segment stands for any number of folders: `**/build` anywhere, `a/**`
///   everything below `a`, `a/**/b` `b` at any depth below `a`.
/// - A trailing `/` matches a folder only.
/// - A pattern with a `/` at its start or in its middle is anchored to the folder the file
///   is in; one with none matches a name at any depth below it, as `.gitignore` reads both.
/// - Leading and trailing white space is not part of the pattern.
///
/// Refused: `!` (negation), `\` (escapes), `?` and `[` (the other wildcards), `**` inside a
/// name, an empty segment, and `.` or `..` as a segment. Negation is left out on purpose:
/// without it, a path a pattern matches is out whatever the lines after say, so a walk never
/// enters a folder it leaves out — a folder of release symbol maps is passed over by name,
/// unread — and no line can bring back something below a folder that is out, which
/// `.gitignore` does not allow either and which is its most common surprise.
public struct PushIgnorePattern: Equatable, Sendable {
    /// The line as written, white space trimmed: what an error and a report quote.
    public let text: String
    /// Counted from 1.
    public let line: Int
    /// The segments as `WildcardPath` matches them, relative to the file's folder: for a
    /// pattern that is not anchored, behind a leading `**`; for one ending in `**`, with a
    /// `*` after it, so `a/**` is what is below `a` and not `a` itself.
    let segments: [String]
    let matchesFoldersOnly: Bool

    public init(_ rawText: String, line: Int) throws {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = text
        self.line = line

        if text.hasPrefix("!") {
            throw PushIgnoreProblem.negation
        }
        if text.contains("\\") {
            throw PushIgnoreProblem.escape
        }
        if let wildcard = text.first(where: { $0 == "?" || $0 == "[" }) {
            throw PushIgnoreProblem.unsupportedWildcard(String(wildcard))
        }

        var body = Substring(text)
        matchesFoldersOnly = body.hasSuffix("/")
        if matchesFoldersOnly {
            body = body.dropLast()
        }
        let anchoredAtStart = body.hasPrefix("/")
        if anchoredAtStart {
            body = body.dropFirst()
        }
        guard !body.isEmpty else {
            throw PushIgnoreProblem.nothingToMatch
        }
        let written = body.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for segment in written {
            guard !segment.isEmpty else {
                throw PushIgnoreProblem.emptySegment
            }
            guard segment != ".", segment != ".." else {
                throw PushIgnoreProblem.relativeSegment(segment)
            }
            guard segment == WildcardPath.anyFolders || !segment.contains(WildcardPath.anyFolders) else {
                throw PushIgnoreProblem.anyFoldersInName(segment)
            }
        }

        var segments = written
        if segments.count > 1, segments.last == WildcardPath.anyFolders {
            segments.append("*")
        }
        let isAnchored = anchoredAtStart || written.count > 1
        self.segments = isAnchored ? segments : [WildcardPath.anyFolders] + segments
    }

    /// Whether the pattern leaves out `path`, given relative to the folder of the file it is
    /// in, as a folder or not.
    public func matches(_ path: [String], isFolder: Bool) -> Bool {
        guard !matchesFoldersOnly || isFolder else {
            return false
        }
        return WildcardPath.matches(pattern: segments, path: path)
    }
}

/// Why a line of a `.semelignore` is not a pattern.
public enum PushIgnoreProblem: Error, Equatable, Sendable {
    case negation
    case escape
    case unsupportedWildcard(String)
    case nothingToMatch
    case emptySegment
    case relativeSegment(String)
    case anyFoldersInName(String)

    /// How a person is told, after the line.
    public var sentence: String {
        switch self {
        case .negation:
            return "starts with '!', and a .semelignore leaves paths out only: no line brings one back"
        case .escape:
            return "holds '\\', and a .semelignore has no escapes"
        case .unsupportedWildcard(let wildcard):
            return "holds '\(wildcard)', and a .semelignore's only wildcards are '*' and '**'"
        case .nothingToMatch:
            return "names no path"
        case .emptySegment:
            return "has an empty segment ('//')"
        case .relativeSegment(let segment):
            return "has '\(segment)' as a segment, and a pattern names paths below its folder"
        case .anyFoldersInName(let segment):
            return "has '\(segment)', and '**' stands alone as a segment"
        }
    }
}

// MARK: - One file

/// What one `.semelignore` says: its patterns, and the folder they are relative to.
public struct PushIgnoreFile: Equatable {
    /// The folder the file is in, relative to the root of the walk that read it.
    public let folder: Path
    public let patterns: [PushIgnorePattern]

    public var path: Path {
        folder / PushIgnore.fileName
    }

    /// Reads a file's text. A blank line and a `#` line are free; every other line is a
    /// pattern or an error naming it, as a lock's `hidden` line is — a line read as
    /// something other than what was meant would leave a file in, or out, without a word.
    public init(text: String, folder: Path) throws {
        self.folder = folder
        var patterns: [PushIgnorePattern] = []
        for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else {
                continue
            }
            let lineNumber = index + 1
            do {
                patterns.append(try PushIgnorePattern(line, line: lineNumber))
            } catch let problem as PushIgnoreProblem {
                throw PushIgnoreError.malformedLine(file: (folder / PushIgnore.fileName).string, line: lineNumber,
                                                    text: line, problem: problem)
            }
        }
        self.patterns = patterns
    }
}

/// Why a `.semelignore` could not be read. A push refuses rather than guessing: a file it
/// cannot read might leave out what the push would otherwise send, or the other way round.
public enum PushIgnoreError: Error, Equatable, CustomStringConvertible {
    /// The path of the file relative to the walk's root, the line and its text, and why.
    case malformedLine(file: String, line: Int, text: String, problem: PushIgnoreProblem)
    case unreadable(file: String, reason: String)

    public var description: String {
        switch self {
        case .malformedLine(let file, let line, let text, let problem):
            return "\(file): line \(line): '\(text)' \(problem.sentence)"
        case .unreadable(let file, let reason):
            return "\(file) cannot be read: \(reason)"
        }
    }
}

// MARK: - The rules over a folder

/// Which pattern left a path out: what a push names when it takes out what the server
/// holds there, and when it is asked for the path by name.
public struct PushIgnoreMatch: Equatable, CustomStringConvertible {
    /// The `.semelignore`, relative to the walk's root.
    public let file: Path
    public let pattern: PushIgnorePattern

    public var description: String {
        "\(file.string) line \(pattern.line): \(pattern.text)"
    }
}

/// The `.semelignore` files in force in one folder: its own, and those of the folders above
/// it up to the root of the walk, outermost first — except across a locked folder.
///
/// A folder `F` beside `F.semel-lock` starts afresh: the files above it do not reach into
/// it, and only the ones inside it count. Its lock records the root `prepare` folded from
/// the copy alone, which no file above the copy could change, so a push of the project has
/// to fold `F` the same way or the lock barrier refuses it. A pattern above `F` can still
/// name `F` itself, which leaves the whole folder out, as it would any folder.
public struct PushIgnoreRules: Equatable {
    public static let none = PushIgnoreRules(files: [])

    public let files: [PushIgnoreFile]

    public func adding(_ file: PushIgnoreFile) -> PushIgnoreRules {
        PushIgnoreRules(files: files + [file])
    }

    /// The first pattern that leaves out `path`, relative to the walk's root, or nil when
    /// none does. A `.semelignore` itself is never left out: it is what says what is.
    public func match(_ path: Path, isFolder: Bool) -> PushIgnoreMatch? {
        guard isFolder || path.lastComponent != PushIgnore.fileName else {
            return nil
        }
        for file in files where path.count > file.folder.count && path.hasPrefix(file.folder) {
            let relative = Array(path.segments.dropFirst(file.folder.count))
            if let pattern = file.patterns.first(where: { $0.matches(relative, isFolder: isFolder) }) {
                return PushIgnoreMatch(file: file.path, pattern: pattern)
            }
        }
        return nil
    }
}
