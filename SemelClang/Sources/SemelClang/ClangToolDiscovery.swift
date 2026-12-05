// ClangToolDiscovery.swift
// SemelClang
//
// Where clang, libtool and lex are on this machine and what version each reports — what this
// package declares to `ToolDiscovery` when it registers.

import Foundation
import SemelNodeKit

enum ClangToolDiscovery {

    /// The compiler, linker and preprocessor are all the clang binary. A link runs `ld`
    /// beside it, whose bytes the descriptor's fingerprint carries too: the linker ships
    /// beside the compiler and can be updated without it.
    static var finder: ToolFinder {
        ToolFinder(name: "clang", locate: { locate("clang") }, version: version(ofToolAt:),
                   companionFingerprint: { siblingBinariesFingerprint(besideToolAt: $0, named: helpers) })
    }

    /// What clang runs from beside itself.
    static let helpers = ["ld"]

    /// The archiver runs libtool: clang writes no static archive itself (B-79).
    static var libtoolFinder: ToolFinder {
        ToolFinder(name: "libtool", locate: { locate("libtool") }, version: libtoolVersion(ofToolAt:))
    }

    /// The lexer generator a target's `.l` files are run through (B-77 item 4): flex, which
    /// the toolchain ships as `lex`.
    static var lexFinder: ToolFinder {
        ToolFinder(name: "lex", locate: { locate("lex") }, version: lexVersion(ofToolAt:),
                   companionFingerprint: { siblingBinariesFingerprint(besideToolAt: $0, named: lexHelpers) })
    }

    /// What lex runs from beside itself. The toolchain's `lex` is a script that runs
    /// `flex` beside it, so the script's bytes say nothing of the scanner generator. flex
    /// expands its skeleton through `m4`, found on `PATH` as the `/usr/bin` shim, which
    /// resolves through the tool's `DEVELOPER_DIR` to the toolchain's `m4` beside lex — a
    /// wrapper that runs `gm4` or `bm4` beside itself. The m4 that expands the skeleton
    /// writes the scanner, so all of them are keyed by their bytes.
    static let lexHelpers = ["bm4", "flex", "gm4", "m4"]

    /// Absolute path to `toolName` in the active toolchain, via `xcrun --find`, or nil if
    /// there is no such tool. Every question this package asks the machine goes through
    /// `MachineQuery`, the one launch-time process runner HermeticityTests allows besides
    /// the sandboxed tool runner.
    static func locate(_ toolName: String) -> String? {
        guard let path = MachineQuery.toolchainAnswer(of: "/usr/bin/xcrun", ["--find", toolName]),
              FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        return path
    }

    /// The version the clang at `path` reports, or nil if it reports nothing recognisable.
    static func version(ofToolAt path: String) -> String? {
        MachineQuery.toolchainAnswer(of: path, ["--version"]).flatMap(parseVersion(from:))
    }

    /// The tool's own version out of its `--version` output: the `Apple clang version
    /// <number>` string, with the parenthesised build identifier when the tool reports one.
    ///
    /// The build identifier is kept deliberately. This string ends up in a ToolDescriptor,
    /// which keys the build cache, and two compilers sharing a marketing version with
    /// different build identifiers are different binaries that can produce different
    /// output.
    static func parseVersion(from output: String) -> String? {
        let pattern = #"Apple clang version [0-9]+(\.[0-9]+)*( \([^)]*\))?"#
        return output.range(of: pattern, options: .regularExpression).map { String(output[$0]) }
    }

    /// The version the lex at `path` reports, or nil if it reports nothing recognisable.
    /// The `flex` beside the script is what runs, so its project stamp supplies Apple's
    /// build when `--version` leaves it out.
    static func lexVersion(ofToolAt path: String) -> String? {
        let flexPath = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("flex").path
        let flexBinary = FileManager.default.contents(atPath: flexPath)
        return MachineQuery.toolchainAnswer(of: path, ["--version"]).flatMap { parseLexVersion(from: $0, flexBinary: flexBinary) }
    }

    /// lex's own version out of its `--version` output, one line of the form `flex 2.6.4
    /// Apple(flex-35)`: flex's release and Apple's build of it, both kept, as two builds of
    /// one release are different binaries. A flex that answers `flex 2.6.4` alone still
    /// carries its build as a project stamp, `@(#)PROGRAM:flex  PROJECT:flex-37`, what
    /// `what` prints; that is rendered as the build `--version` would have named.
    static func parseLexVersion(from output: String, flexBinary: Data? = nil) -> String? {
        let pattern = #"flex [0-9]+(\.[0-9]+)*( Apple\([^)]*\))?"#
        guard let range = output.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        let reported = String(output[range])
        guard !reported.contains("Apple("),
              let build = flexBinary.flatMap(flexProject(fromBinary:)) else {
            return reported
        }
        return reported + " Apple(" + build + ")"
    }

    /// The `flex-37` out of the `PROJECT:flex-37` stamp in a flex binary, or nil if it has none.
    static func flexProject(fromBinary data: Data) -> String? {
        let marker = Data("PROJECT:".utf8)
        guard let range = data.range(of: marker) else {
            return nil
        }
        let projectCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789.-_".utf8)
        let project = data[range.upperBound...].prefix { projectCharacters.contains($0) }
        guard project.starts(with: Data("flex-".utf8)), project.count > "flex-".utf8.count else {
            return nil
        }
        return String(decoding: project, as: UTF8.self)
    }

    /// The version the libtool at `path` reports, or nil if it reports nothing recognisable.
    static func libtoolVersion(ofToolAt path: String) -> String? {
        MachineQuery.toolchainAnswer(of: path, ["-V"]).flatMap(parseLibtoolVersion(from:))
    }

    /// libtool's own version out of its `-V` output, one line of the form `Apple Inc.
    /// version cctools_ld-1267` — the cctools release, which is what tells two libtools
    /// apart, so the whole line is kept.
    static func parseLibtoolVersion(from output: String) -> String? {
        let pattern = #"Apple Inc\. version [^\s]+"#
        return output.range(of: pattern, options: .regularExpression).map { String(output[$0]) }
    }
}
