// ExternalPathSanitizer.swift
// semel

import Foundation
import SemelNodeKit

final class ExternalPathSanitizer {

    /// Expand and canonicalise a path entered by the user:
    /// - `~` → home directory
    /// - relative paths → absolute (resolved against `currentDirectoryPath`)
    /// - `.` / `..` components → standardised
    /// - symlinks → resolved
    static func expandPartialPath(_ path: String) -> String {
        var expanded = path

        if expanded.hasPrefix("~") {
            expanded = (expanded as NSString).expandingTildeInPath
        }

        if !expanded.hasPrefix("/") {
            let cwd = FileManager.default.currentDirectoryPath
            expanded = (cwd as NSString).appendingPathComponent(expanded)
        }

        expanded = (expanded as NSString).standardizingPath
        return  (expanded as NSString).resolvingSymlinksInPath
    }

    /// Where `argument` — a path on disk as a command was given it, the place `push` sends
    /// from or `watch` watches — is under `baseDirectory`: its path from there, empty for the
    /// base itself; nil when it names a place anywhere else.
    ///
    /// Relative, it is read from `currentDirectory`, the session's folder under the base;
    /// from `~`, from the home folder; absolute, as it is. `.` and `..` are folded as a shell
    /// folds them, so `..` past the base's root is outside it — never the file of that name
    /// inside — and a path that climbs out and back in by the base's name is inside. The
    /// base and the path are compared as written and with symlinks resolved, `/var` against
    /// `/private/var` either way round, even for a wildcard or a file not there, whose
    /// nearest existing folder is resolved.
    static func pathUnderBase(_ argument: String, baseDirectory: String, currentDirectory: Path) -> Path? {
        let expanded = argument.hasPrefix("~") ? (argument as NSString).expandingTildeInPath : argument
        let absolute = expanded.hasPrefix("/")
            ? expanded
            : "\(baseDirectory)/\(currentDirectory.string)/\(expanded)"
        let target = folded(absolute)
        let roots = [folded(baseDirectory), resolvedThroughExistingFolders(folded(baseDirectory))]
        let targets = [target, resolvedThroughExistingFolders(target)]
        for candidate in targets {
            for root in roots {
                if candidate == root {
                    return .empty
                }
                let prefix = root == "/" ? root : root + "/"
                if candidate.hasPrefix(prefix) {
                    return Path(String(candidate.dropFirst(prefix.count)))
                }
            }
        }
        return nil
    }

    /// An absolute path with `.`, `..` and repeated slashes folded away, as written: no
    /// link followed, `..` at `/` staying there.
    static func folded(_ absolutePath: String) -> String {
        var segments: [Substring] = []
        for segment in absolutePath.split(separator: "/") {
            switch segment {
            case ".":  continue
            case "..": _ = segments.popLast()
            default:   segments.append(segment)
            }
        }
        return "/" + segments.joined(separator: "/")
    }

    /// `path`, folded, with every link in its longest existing ancestor resolved
    /// (`realpath`), and the rest — a wildcard, a file not there yet — kept as written.
    static func resolvedThroughExistingFolders(_ path: String) -> String {
        var existing = path
        var rest: [String] = []
        while existing != "/" {
            if let resolved = realpath(existing, nil) {
                defer { free(resolved) }
                let head = String(cString: resolved)
                return rest.isEmpty ? head : (head == "/" ? "" : head) + "/" + rest.reversed().joined(separator: "/")
            }
            rest.append((existing as NSString).lastPathComponent)
            existing = (existing as NSString).deletingLastPathComponent
        }
        return path
    }
}

