//
//  RustCrateDeclaration.swift
//  SemelSwift
//
//  A package's `semel.rust` (B-172): the file beside a `Package.swift` that says one of its
//  binary targets is a Rust crate's library, which Semel builds with cargo rather than
//  reading a prebuilt `.xcframework`. NearbyChat's is
//
//      binaryTarget=nearby_chat_olmFFI
//      crate=rust
//      sources=Cargo.toml,Cargo.lock,uniffi.toml,uniffi-bindgen.rs,src/
//      library=nearby_chat_olm
//      bindgen=uniffi-bindgen
//      bindgenFeatures=bindgen
//      swiftBindings=ios/Sources/NearbyChatOlm/Generated
//
//  Written by the package, in the config files' format, so it travels with the package to
//  every app that uses it. The crate's sources are named because the crate's folder holds
//  cargo's own `target/` as well, which a push of the folder would send whole.

import Foundation
import SemelNodeKit

public struct RustCrateDeclaration: Equatable {

    public static let fileName = "semel.rust"

    /// The binary target the crate's library stands for.
    public let binaryTarget: String
    /// The crate's folder, relative to the package's.
    public let crate: String
    /// The crate's files and folders, relative to its folder. A folder is written with a
    /// trailing `/` and stands for everything below it.
    public let sources: [Source]

    public struct Source: Equatable {
        public let path: String
        public let isFolder: Bool
    }
    /// The library's name, `[lib] name` in `Cargo.toml`: `libnearby_chat_olm.a`.
    public let library: String
    /// The crate's binary that generates its UniFFI bindings, and the features it needs;
    /// nil when the package carries its own Swift side.
    public let bindgen: String?
    public let bindgenFeatures: [String]
    /// Where the generated Swift belongs, relative to the package's folder: in the target
    /// whose folder holds it, which compiles it in place of whatever a script left there.
    public let swiftBindings: String?

    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let missing: [String]
        public var description: String { "\(RustCrateDeclaration.fileName) does not say \(missing.joined(separator: ", "))" }
    }

    public init(text: String) throws {
        let values = [String: String](plainText: text)
        let required = ["binaryTarget", "crate", "sources", "library"]
        let missing = required.filter { values[$0] == nil }
        guard missing.isEmpty, let binaryTarget = values["binaryTarget"], let crate = values["crate"],
              let sources = values["sources"], let library = values["library"] else {
            throw Invalid(missing: missing)
        }
        self.binaryTarget    = binaryTarget
        self.crate           = Self.trimmed(crate)
        self.sources         = Self.list(sources).map { Source(path: Self.trimmed($0), isFolder: $0.hasSuffix("/")) }
        self.library         = library
        self.bindgen         = values["bindgen"]
        self.bindgenFeatures = Self.list(values["bindgenFeatures"] ?? "")
        self.swiftBindings   = values["swiftBindings"].map(Self.trimmed)
    }

    private static func list(_ value: String) -> [String] {
        value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// A relative path without a leading `./` or a trailing `/`.
    private static func trimmed(_ path: String) -> String {
        var path = path
        while path.hasPrefix("./") {
            path.removeFirst(2)
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}
