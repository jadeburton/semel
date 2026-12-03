// CargoRun.swift
// SemelRust
//
// What every cargo run here shares (B-172): the settings, and the sandbox a crate is built
// in — the crate's files at its root, the crates it depends on, vendored by
// `semel-swift prepare`, under `vendor/`, a cargo home whose one file points crates.io at
// them, and the target folder. Offline and `--locked`: cargo reads nothing the wires do not
// carry. rustc is told to record the sandbox as `/semel`, so a library names no folder a
// run had and two runs write the same bytes.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - Configuration

struct CargoConfiguration {
    let toolDescriptor: ToolDescriptor
    /// The rustc beside cargo, which `RUSTC` names: a machine setting, written by
    /// `semel-swift prepare` with the descriptor.
    let rustcPath: String
    /// The `[lib] name` of the crate: `nearby_chat_olm` for `libnearby_chat_olm.a`. A
    /// literal from the converter, which reads it from the package's `semel.rust`.
    let library: String
    /// The features the run turns on, comma-joined; none when not stated.
    let features: [String]

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        rustcPath = required.value("rustcPath")
        library = required.value("library")
        try required.check()
        features = (properties["features"] ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty }
    }

    static let settingNamespace = "rust.cargo"
    static let machineSettingKeys: Set<String> = ["rustcPath"]
}

// MARK: - The sandbox

enum CargoSandbox {
    /// The crate is the sandbox's root, where the tools run: `uniffi-bindgen` asks
    /// `cargo metadata` about the folder it runs in, and has no way to name another.
    static let crateFolder  = ""
    static let vendorFolder = "vendor"
    static let homeFolder   = "cargo-home"
    static let targetFolder = "target"

    /// crates.io replaced by the vendored folder, relative to the sandbox: cargo reads a
    /// path in its home's config relative to the folder that holds the home.
    static let homeConfiguration = """
        [source.crates-io]
        replace-with = "vendored-sources"

        [source.vendored-sources]
        directory = "\(vendorFolder)"

        """

    /// The files on `port`, each keyed by its input path, laid under `folder` at its path
    /// below `root`: a vendored crate's `src/lib.rs` as `vendor/<crate>/src/lib.rs`, and
    /// the crate's own, under `crateFolder`, the sandbox's root, as `src/lib.rs`. A wire
    /// outside that root is the formula's mistake, said by name.
    static func files(on port: String, of input: ProcessInput, below root: String, under folder: String) throws -> [FileNameAndContent] {
        try (input.inputValues[port] ?? [:]).sorted { $0.key < $1.key }.map { path, value in
            guard path.hasPrefix(root + "/") else {
                throw ErrorCondition.wireOutsideFolder(port: port, wire: path, folder: root)
            }
            let relative = String(path.dropFirst(root.count + 1))
            return FileNameAndContent(filePath: folder.isEmpty ? relative : "\(folder)/\(relative)", hash: try value.expectValue())
        }
    }

    /// What cargo checks a vendored crate against, one in each crate's folder.
    static let checksumFileName = ".cargo-checksum.json"

    /// The vendored crates on `port`, laid as `files` lays them, but for each crate's
    /// checksum file, which keeps the crate's own checksum, the one `Cargo.lock` pins, and
    /// lists no files. Cargo checks each file a checksum file lists, and lists the crate's
    /// dot-named ones too — `.cargo_vcs_info.json`, `.github/` — which a push never sends;
    /// each file that is laid is pinned by its hash on its wire already.
    static func vendorFiles(on port: String, of input: ProcessInput, below root: String) throws -> [FileNameAndContent] {
        try files(on: port, of: input, below: root, under: vendorFolder).map { file in
            guard (file.filePath as NSString).lastPathComponent == checksumFileName else {
                return file
            }
            return FileNameAndContent(filePath: file.filePath, hash: try packageChecksum(of: try file.hash.resolveAsString()).intern())
        }
    }

    /// A checksum file that keeps `text`'s package checksum and lists no files: `null` for
    /// a crate with none, as cargo writes for one vendored from git.
    static func packageChecksum(of text: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        let package = (object?["package"] as? String).map { "\"\($0)\"" } ?? "null"
        return "{\"files\":{},\"package\":\(package)}"
    }

    /// Everything a run lays down besides the crate's files and the vendored crates.
    static func homeFiles() throws -> [FileNameAndContent] {
        [FileNameAndContent(filePath: "\(homeFolder)/config.toml", hash: try homeConfiguration.intern())]
    }

    /// The environment every run has: its home, its compiler, its target folder, and rustc
    /// told to write `/semel` for the sandbox in every path it records.
    static func environment(configuration: CargoConfiguration) -> [String: String] {
        ["CARGO_HOME": homeFolder,
         "CARGO_TARGET_DIR": targetFolder,
         "CARGO_INCREMENTAL": "0",
         "CARGO_TERM_COLOR": "never",
         "RUSTC": configuration.rustcPath,
         "CARGO_ENCODED_RUSTFLAGS": "--remap-path-prefix=\(ToolSandbox.realRootToken)=\(ToolSandbox.canonicalRootName)"]
    }

    /// The arguments that make a run offline and pinned: the lock as it is, nothing fetched.
    static func pinnedArguments(configuration: CargoConfiguration) -> [String] {
        ["--release", "--locked", "--offline", "--manifest-path", crateFolder.isEmpty ? "Cargo.toml" : "\(crateFolder)/Cargo.toml"]
            + (configuration.features.isEmpty ? [] : ["--features", configuration.features.joined(separator: ",")])
    }
}

// MARK: - Platforms

/// The Rust target a build for an Apple target triple compiles for, and the deployment
/// version rustc is told through the environment, as Xcode tells clang.
struct RustTarget: Equatable {
    let triple: String
    let deploymentVariable: String
    let deploymentVersion: String

    /// `arm64-apple-ios17.0` → `aarch64-apple-ios`, `IPHONEOS_DEPLOYMENT_TARGET=17.0`;
    /// `arm64-apple-ios17.0-simulator` → `aarch64-apple-ios-sim`; `arm64-apple-macosx14.0`
    /// → `aarch64-apple-darwin`. Nil for a triple with no Rust target here.
    init?(appleTarget: String) {
        let parts = appleTarget.split(separator: "-").map(String.init)
        let architectures = ["arm64": "aarch64", "x86_64": "x86_64"]
        guard parts.count == 3 || (parts.count == 4 && parts[3] == "simulator"), parts[1] == "apple",
              let architecture = architectures[parts[0]],
              let system = Self.systems.first(where: { parts[2].hasPrefix($0.name) }) else {
            return nil
        }
        let isSimulator = parts.count == 4
        guard !isSimulator || system.simulatorTriple != nil else {
            return nil
        }
        // Apple's arm64 simulator is a target of its own; its x86_64 one is the device's
        // triple, as Rust names it.
        let simulatorSuffix = architecture == "aarch64" ? (system.simulatorTriple ?? "") : ""
        triple = "\(architecture)-apple-\(system.rustSystem)" + (isSimulator ? simulatorSuffix : "")
        deploymentVariable = system.deploymentVariable
        deploymentVersion = String(parts[2].dropFirst(system.name.count))
    }

    /// Each Apple system a triple names, with what Rust calls it and the variable its
    /// deployment version is given in; `simulatorTriple` the suffix of its arm64
    /// simulator's Rust triple, nil for a system with no simulator.
    private static let systems: [(name: String, rustSystem: String, deploymentVariable: String, simulatorTriple: String?)] = [
        ("ios", "ios", "IPHONEOS_DEPLOYMENT_TARGET", "-sim"),
        ("macosx", "darwin", "MACOSX_DEPLOYMENT_TARGET", nil),
    ]
}
