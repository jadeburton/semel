//
//  ShippedBinary.swift
//  SemelNodeKit
//
//  The binaries Semel builds for the tools it runs, and ships beside its executables
//  (B-172): the launcher a confined tool runs under, and the library a test run is
//  inserted with.
//

import Foundation

/// A binary Semel ships beside its executables for a tool's run to use, found where it was
/// built and keyed by its bytes.
///
/// Found, not discovered: it is not the machine's, like `xctest`, but Semel's own, built
/// with it by SwiftPM into the folder `semelserv` is in (`swift build` puts every product
/// of the root package there, and the launcher beside the server that depends on it). A
/// test of a package is not run from that folder, so the folder of each loaded `.xctest`
/// bundle is searched too: the package's own products are built beside its test bundle.
///
/// A machine fact, declared as the tool binary's is: its bytes go into the key of every
/// node whose run it is part of (`cacheKeyMaterial`), so a run under one launcher or one
/// library is never handed back for a run under another. ISSUE: like the tool binary's,
/// the fingerprint has no line in the machine file, so a Semel rebuilt with different
/// bytes keys those nodes apart but does not wake them; making it an input is B-03's.
public enum ShippedBinary: String, CaseIterable, Sendable {
    /// `semel-confine`: applies `ToolSandbox.confinementProfile` and becomes the tool, as
    /// `sandbox-exec` would, but is not a protected program, so the `DYLD_*` variables reach
    /// the tool.
    case confiningLauncher = "semel-confine"

    /// `libSemelTestConditions.dylib`: inserted with `DYLD_INSERT_LIBRARIES`, it sets
    /// Foundation's locale from `SEMEL_LOCALE`, starts the wall clock at `SEMEL_CLOCK_START`,
    /// moves it by `SEMEL_CLOCK_SHIFT` and seeds every random generator from `SEMEL_RANDOM_SEED`,
    /// before any test runs.
    case testConditionsLibrary = "libSemelTestConditions.dylib"

    /// `semel-clang-scan`: loads the toolchain's `libclang.dylib` and runs clang's
    /// dependency scanner over one command line, writing the modules it reaches and the
    /// command that builds each (#276). A program of its own rather than the library
    /// loaded into the server: the scanner is an experimental API, and a crash in it
    /// fails one node. Built by SemelClang, beside whatever depends on it.
    case clangScanner = "semel-clang-scan"

    /// The folders searched, in order. Process-global and swappable, like the registries: a
    /// test points it at a folder of its own.
    public static var searchFolders: [URL] = defaultSearchFolders

    /// The folder the running executable is in, its links resolved, then the folder of each
    /// loaded test bundle.
    public static var defaultSearchFolders: [URL] {
        let executableFolder = Bundle.main.executableURL.map { [$0.resolvingSymlinksInPath().deletingLastPathComponent()] } ?? []
        let testBundleFolders = Bundle.allBundles
            .map(\.bundleURL)
            .filter { $0.pathExtension == "xctest" }
            .map { $0.resolvingSymlinksInPath().deletingLastPathComponent() }
        return executableFolder + testBundleFolders
    }

    /// Where the binary is, or nil when no folder searched has it.
    public var path: String? {
        Self.searchFolders
            .map { $0.appendingPathComponent(rawValue).path }
            .first { FileManager.default.isReadableFile(atPath: $0) }
    }

    /// Where the binary is, or an error naming the folders searched.
    public func requirePath() throws -> String {
        guard let path else {
            throw ShippedBinaryError.notFound(name: rawValue, searched: Self.searchFolders.map(\.path))
        }
        return path
    }

    /// The binary's name and the fingerprint of its bytes, a line of a node's key. A binary
    /// that is not there is keyed as absent: the run it was asked for fails, and a key it
    /// never uses is worth nothing.
    public var cacheKeyMaterial: String {
        "\(rawValue)=\(path.flatMap { toolBinaryFingerprint(ofFileAt: $0) } ?? "absent")"
    }
}

public enum ShippedBinaryError: Error, CustomStringConvertible {
    case notFound(name: String, searched: [String])

    public var description: String {
        switch self {
        case .notFound(let name, let searched):
            return "Semel's \(name) is not beside its executables (looked in \(searched.joined(separator: ", "))); "
                 + "build Semel with every product of its package"
        }
    }
}
