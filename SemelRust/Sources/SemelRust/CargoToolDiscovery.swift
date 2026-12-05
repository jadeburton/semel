// CargoToolDiscovery.swift
// SemelRust
//
// Where cargo is on this machine and what version it reports — what this package declares
// to `ToolDiscovery` when it registers (B-172).

import Foundation
import SemelNodeKit

enum CargoToolDiscovery {

    /// cargo, with the rustc beside it: what builds a crate is the compiler, so its bytes
    /// and its driver library's are in the descriptor's fingerprint with cargo's.
    static var finder: ToolFinder {
        ToolFinder(name: "cargo", locate: locate, version: version(ofToolAt:), companionFingerprint: compilerFingerprint(besideToolAt:))
    }

    /// The toolchain's own cargo, as rustup names it for the active toolchain: rustup's
    /// `~/.cargo/bin/cargo` is a proxy that finds the toolchain through `HOME`, which a
    /// tool's sandbox replaces. Without rustup, a cargo on the usual paths, which is the
    /// toolchain's own.
    static func locate() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let rustup = "\(home)/.cargo/bin/rustup"
        if FileManager.default.isExecutableFile(atPath: rustup),
           let answer = MachineQuery.toolchainAnswer(of: rustup, ["which", "cargo"]) {
            let path = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return ["/opt/homebrew/bin/cargo", "/usr/local/bin/cargo"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The rustc beside a cargo: what `RUSTC` names, so cargo runs the toolchain's compiler
    /// and not a proxy.
    static func rustcPath(besideCargoAt path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("rustc").path
    }

    /// `cargo 1.94.1 (29ea6fb6a 2026-03-24)`: the version with the commit it was built from.
    static func version(ofToolAt path: String) -> String? {
        MachineQuery.toolchainAnswer(of: path, ["--version"]).flatMap(parseVersion(from:))
    }

    static func parseVersion(from output: String) -> String? {
        output.range(of: #"cargo [0-9]+(\.[0-9]+)*(-[a-z0-9.]+)?( \([^)]*\))?"#, options: .regularExpression)
            .map { String(output[$0]) }
    }

    /// The rustc beside cargo and the driver library it loads, by their bytes: rustc itself
    /// is a small launcher, and the compiler is `lib/librustc_driver-*.dylib`.
    static func compilerFingerprint(besideToolAt path: String) -> String? {
        let rustc = rustcPath(besideCargoAt: path)
        let libraries = URL(fileURLWithPath: rustc).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib")
        let drivers = ((try? FileManager.default.contentsOfDirectory(atPath: libraries.path)) ?? [])
            .filter { $0.hasPrefix("librustc_driver") }
            .sorted()
        let lines = [("rustc", rustc)] + drivers.map { ($0, libraries.appendingPathComponent($0).path) }
        let fingerprints = lines.compactMap { name, file in toolBinaryFingerprint(ofFileAt: file).map { "\(name)=\($0)" } }
        return fingerprints.isEmpty ? nil : fingerprints.joined(separator: "\n")
    }
}
