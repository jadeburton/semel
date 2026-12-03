//
//  Crates.swift
//  semel-swift
//
//  What `prepare` does for the Rust crates the build's packages declare (B-172): every
//  package with a `semel.rust` names a crate, and the crates each depends on are vendored,
//  `cargo vendor --locked`, into the root's `Dependencies/Cargo`, where the converter's
//  formula reads them and cargo, offline in its sandbox, builds from them. One folder for
//  every crate of the build, as `Dependencies` is one folder for every package.

import Foundation
import SemelRust
import SemelSwift

/// A crate a package declares, its `Cargo.toml`, and the `.xcframework` its binary target
/// names, which the crate's library stands for and nothing builds.
public struct DeclaredCrate: Equatable {
    public var package: URL
    public var manifest: URL
    public var artifact: URL?
}

extension Preparation {

    /// Every crate the packages declare, reached from `summaries` and their `.package(path:)`
    /// dependencies, read with `summarize` as they are met. Sorted, each once.
    static func declaredCrates(reachedFrom summaries: [PackageSummary],
                               summarize: (URL) throws -> PackageSummary) throws -> [DeclaredCrate] {
        var byFolder: [String: PackageSummary] = [:]
        for summary in summaries {
            byFolder[summary.folder.standardizedFileURL.path] = summary
        }
        var pending = summaries.flatMap(\.pathDependencies)
        while let next = pending.popLast() {
            let folder = next.standardizedFileURL
            guard byFolder[folder.path] == nil, let summary = try? summarize(folder) else {
                continue
            }
            byFolder[folder.path] = summary
            pending += summary.pathDependencies
        }
        var crates: [DeclaredCrate] = []
        for (path, summary) in byFolder.sorted(by: { $0.key < $1.key }) {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            let file = folder.appendingPathComponent(RustCrateDeclaration.fileName)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                continue
            }
            let declaration: RustCrateDeclaration
            do {
                declaration = try RustCrateDeclaration(text: text)
            } catch {
                throw Vendoring.Failure(description: "\(file.path): \(error)")
            }
            let artifact = summary.binaryTargets.first { $0.name == declaration.binaryTarget }?.path
            crates.append(DeclaredCrate(package: folder,
                                        manifest: folder.appendingPathComponent(declaration.crate).appendingPathComponent("Cargo.toml")
                                                        .standardizedFileURL,
                                        artifact: artifact.map { folder.appendingPathComponent($0).standardizedFileURL }))
        }
        return crates
    }

    /// An empty `.xcframework` where each crate's binary target names one and none is
    /// there, for SwiftPM's resolution, which refuses a `path:` binary target with no
    /// artifact though it reads nothing of it; removed by the caller once resolution is
    /// done, so neither Xcode nor a later build finds a framework that holds nothing. The
    /// ones placed.
    static func placeArtifactPlaceholders(for crates: [DeclaredCrate]) throws -> [URL] {
        var placed: [URL] = []
        for artifact in crates.compactMap(\.artifact) where !FileManager.default.fileExists(atPath: artifact.path) {
            // The topmost folder that is not there is what goes again, the artifact with it.
            var topmost = artifact
            while !FileManager.default.fileExists(atPath: topmost.deletingLastPathComponent().path) {
                topmost = topmost.deletingLastPathComponent()
            }
            try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
            let plist: [String: Any] = ["AvailableLibraries": [], "CFBundlePackageType": "XFWK", "XCFrameworkFormatVersion": "1.0"]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: artifact.appendingPathComponent("Info.plist"))
            placed.append(topmost)
        }
        return placed
    }

    static func removeArtifactPlaceholders(_ placed: [URL]) {
        for artifact in placed {
            try? FileManager.default.removeItem(at: artifact)
        }
    }

    /// The folder under `Dependencies` the crates are vendored into.
    static let cargoVendorFolderName = "Cargo"

    /// `cargo vendor` for every crate at once, `--locked` so each lock is what is vendored,
    /// into `Dependencies/Cargo`, replacing what was there. Nothing to do for no crate.
    static func vendorCrates(_ crates: [DeclaredCrate], into dependencies: URL) throws -> URL? {
        guard let first = crates.first else {
            return nil
        }
        guard let cargo = SemelRust.cargoPath() else {
            throw Vendoring.Failure(description: "the packages declare Rust crates (\(crates.map(\.manifest.path).joined(separator: ", "))) "
                                    + "and there is no cargo on this machine; install Rust with rustup")
        }
        let destination = dependencies.appendingPathComponent(cargoVendorFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: dependencies, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: cargo)
        process.arguments = ["vendor", "--locked", "--versioned-dirs", "--manifest-path", first.manifest.path]
            + crates.dropFirst().flatMap { ["--sync", $0.manifest.path] }
            + [destination.path]
        // What cargo prints is the source replacement a `.cargo/config.toml` would need;
        // the build writes its own, so it goes nowhere.
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Vendoring.Failure(description: "cargo vendor failed (exit \(process.terminationStatus)) for "
                                    + crates.map(\.manifest.path).joined(separator: ", "))
        }
        // Locked like a vendored package, the lock naming every dot-named file below: a
        // push passes over dot-names but the ones a lock names (B-77 item 5), and cargo
        // refuses a vendored crate without its `.cargo-checksum.json`.
        let copied = Vendoring.Copied(name: cargoVendorFolderName, source: destination, destination: destination)
        try Vendoring.writeLock(for: copied, facts: Vendoring.ManifestFacts(hiddenFiles: try hiddenFiles(below: destination)))
        return destination
    }

    /// The dot-named files below `folder`, relative to it, in folders that are not
    /// dot-named themselves: what cargo writes beside each crate it vendors.
    static func hiddenFiles(below folder: URL) throws -> [String] {
        let manager = FileManager.default
        var found: [String] = []
        var pending = [""]
        while let relative = pending.popLast() {
            let current = relative.isEmpty ? folder : folder.appendingPathComponent(relative, isDirectory: true)
            for name in try manager.contentsOfDirectory(atPath: current.path) {
                let path = relative.isEmpty ? name : "\(relative)/\(name)"
                var isFolder: ObjCBool = false
                guard manager.fileExists(atPath: current.appendingPathComponent(name).path, isDirectory: &isFolder) else {
                    continue
                }
                switch (name.hasPrefix("."), isFolder.boolValue) {
                case (true, false): found.append(path)
                case (false, true): pending.append(path)
                default: continue
                }
            }
        }
        return found.sorted()
    }
}
