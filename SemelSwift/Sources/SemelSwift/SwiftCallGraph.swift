//
//  SwiftCallGraph.swift
//  SemelSwift
//
//  What one module's code calls, as a value: read from the index store its compile wrote,
//  and what the test walk reads to decide whether a test class may be a node (B-172, the
//  test-nodes design, step 3). A value, not the index store itself: the store holds
//  absolute paths and times, and what crosses a port must be the same on every machine.
//

import Foundation
import SemelNodeKit

public struct SwiftCallGraph: PolySerializable, Equatable {
    public static let kind: UInt = 54

    /// The module the graph is of: `Models`.
    public let module: String
    /// Every type the module defines, sorted by USR.
    public let types: [TypeDefinition]
    /// Every function, method, initializer, accessor and closure-owning body the module
    /// defines, sorted by USR.
    public let definitions: [Definition]
    /// Every symbol a definition here reaches that is defined in another module, the SDK
    /// and the Swift runtime included, sorted by USR: what the walk looks up in the
    /// project's list.
    public let externals: [Symbol]
    /// The modules of `externals` that the SDK or the toolchain provides, sorted: code the
    /// walk cannot read, but whose every way to vary is held at the leaves below it (the
    /// test-leaves design), so a call into one that no list line names is pure.
    public let sdkModules: [String]

    public init(module: String, types: [TypeDefinition], definitions: [Definition], externals: [Symbol],
                sdkModules: [String] = []) {
        self.module = module
        self.types = types.sorted { $0.symbol.usr < $1.symbol.usr }
        self.definitions = definitions.sorted { $0.symbol.usr < $1.symbol.usr }
        self.externals = externals.sorted { $0.usr < $1.usr }
        self.sdkModules = Array(Set(sdkModules)).sorted()
    }

    /// The same graph, with the modules of its externals for which `isProvided` holds as its
    /// `sdkModules`.
    func withSDKModules(_ isProvided: (String) -> Bool) -> SwiftCallGraph {
        let modules = Set(externals.compactMap(\.module)).sorted().filter(isProvided)
        return SwiftCallGraph(module: module, types: types, definitions: definitions, externals: externals,
                              sdkModules: modules)
    }

    /// A symbol by its USR and the names a person reads it by.
    public struct Symbol: Codable, Equatable {
        /// The index's unified symbol resolution: the same symbol has the same USR in
        /// every module that names it.
        public let usr: String
        /// The module that defines it, when the index says: `Foundation`.
        public let module: String?
        /// Its name with its container's: `Date.init()`, `JSONDecoder.decode(_:from:)`.
        public let qualifiedName: String

        public init(usr: String, module: String?, qualifiedName: String) {
            self.usr = usr
            self.module = module
            self.qualifiedName = qualifiedName
        }
    }

    /// A class, struct, enum, protocol or extension's type, with what it inherits from.
    public struct TypeDefinition: Codable, Equatable {
        public let symbol: Symbol
        /// The USRs of the classes it inherits from and the protocols it conforms to,
        /// sorted: an `XCTestCase` subclass names `c:objc(cs)XCTestCase`, directly or
        /// through a base class of its own.
        public let bases: [String]

        public init(symbol: Symbol, bases: [String]) {
            self.symbol = symbol
            self.bases = bases.sorted()
        }
    }

    /// One body of code and what it reaches.
    public struct Definition: Codable, Equatable {
        public let symbol: Symbol
        /// The USR of the type it is a member of, nil for a free function.
        public let container: String?
        /// The USRs of every function, method, initializer, accessor and variable its body
        /// calls or reads, its closures' bodies included, sorted and unique.
        public let calls: [String]
        /// The USRs of the methods it overrides and the protocol requirements it
        /// implements, sorted: a call to one of those may reach it.
        public let overrides: [String]

        public init(symbol: Symbol, container: String?, calls: [String], overrides: [String]) {
            self.symbol = symbol
            self.container = container
            self.calls = Array(Set(calls)).sorted()
            self.overrides = Array(Set(overrides)).sorted()
        }
    }
}
