//
//  TuistGlob.swift
//  SemelTuist
//
//  The globs a manifest names its sources and resources by, matched over the files a
//  folder's tree lists. Tuist expands them when it generates, against the disk; Semel
//  expands them in the converter, against the trees of the folders they start in, so a
//  file that appears or goes changes the tree, which runs the converter again — the way
//  Xcode's project changes when `tuist generate` is run again.
//
//  The syntax is the one Tuist's globs use: `*` and `?` within one name, `**` for any
//  number of folders, `{a,b}` for either. A hidden file or folder is never matched by a
//  wildcard, as a formula's wildcards never match one.

import Foundation

struct TuistGlob: Equatable {
    /// The pattern relative to the project's folder, `App/Sources/**`.
    let pattern: String

    /// The folders written out before the first wildcard: the folder whose tree the glob
    /// is matched over. The whole pattern when it has no wildcard.
    var fixedPrefix: String {
        var fixed: [Substring] = []
        for segment in pattern.split(separator: "/") {
            guard !Self.hasWildcard(segment) else {
                break
            }
            fixed.append(segment)
        }
        return fixed.joined(separator: "/")
    }

    var hasWildcard: Bool { Self.hasWildcard(Substring(pattern)) }

    static func hasWildcard(_ text: Substring) -> Bool {
        text.contains { "*?{[".contains($0) }
    }

    /// Whether `path`, relative to the project's folder, is one the pattern names.
    func matches(_ path: String) -> Bool {
        let pathSegments = path.split(separator: "/").map(String.init)
        return Self.expandingBraces(pattern).contains { alternative in
            Self.match(Array(alternative.split(separator: "/").map(String.init))[...], pathSegments[...])
        }
    }

    /// The pattern once per alternative of its first `{…}`, recursively.
    static func expandingBraces(_ pattern: String) -> [String] {
        guard let open = pattern.firstIndex(of: "{"),
              let close = pattern[open...].firstIndex(of: "}") else {
            return [pattern]
        }
        let head = pattern[..<open]
        let tail = pattern[pattern.index(after: close)...]
        let choices = pattern[pattern.index(after: open)..<close].split(separator: ",", omittingEmptySubsequences: false)
        return choices.flatMap { expandingBraces(String(head) + $0 + tail) }
    }

    private static func match(_ pattern: ArraySlice<String>, _ path: ArraySlice<String>) -> Bool {
        guard let segment = pattern.first else {
            return path.isEmpty
        }
        if segment == "**" {
            let rest = pattern.dropFirst()
            // `**` takes no folder, or one more and tries again; it never enters a hidden one.
            if match(rest, path) {
                return true
            }
            guard let name = path.first, !name.hasPrefix(".") else {
                return false
            }
            // A trailing `**` names every file at any depth below.
            return match(pattern, path.dropFirst())
        }
        guard let name = path.first, matchName(Array(segment)[...], Array(name)[...], hidden: name.hasPrefix(".")) else {
            return false
        }
        return match(pattern.dropFirst(), path.dropFirst())
    }

    /// One name against one segment: `*` any run of characters, `?` one character.
    private static func matchName(_ pattern: ArraySlice<Character>, _ name: ArraySlice<Character>, hidden: Bool) -> Bool {
        if hidden, let first = pattern.first, first == "*" || first == "?" {
            return false
        }
        guard let token = pattern.first else {
            return name.isEmpty
        }
        switch token {
        case "*":
            var rest = name
            while true {
                if matchName(pattern.dropFirst(), rest, hidden: false) {
                    return true
                }
                guard !rest.isEmpty else {
                    return false
                }
                rest = rest.dropFirst()
            }
        case "?":
            return !name.isEmpty && matchName(pattern.dropFirst(), name.dropFirst(), hidden: false)
        default:
            return name.first == token && matchName(pattern.dropFirst(), name.dropFirst(), hidden: false)
        }
    }
}
