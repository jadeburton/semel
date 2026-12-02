//
//  SwiftCallGraphReading.swift
//  SemelSwift
//
//  What a module's index store says about its calls, as a `SwiftCallGraph` (B-172): which
//  bodies of code the module defines, what each calls or reads, what it overrides, and
//  what its types inherit from.
//
//  What the index records, measured on Swift 6.4 (`SwiftCompilerCallGraphTests` pins it):
//  a call or a read inside a closure is attributed to the function the closure is in, as
//  is one inside a local function, which the index does not describe on its own (no
//  `-index-include-locals`); a protocol requirement's witness is an `overrideOf` of the
//  requirement, as an overriding method is of the method it overrides; and a stored
//  property's initializer expression is attributed to the property itself.
//

import Foundation
import SemelCIndexStore

extension SwiftCallGraph {

    /// The graph of `module` from the occurrences its index store holds.
    ///
    /// A definition is every function, method, initializer, deinitializer, accessor and
    /// subscript accessor the module defines, and every property or variable whose
    /// initializer calls something: the property's own USR stands for that expression. An
    /// initializer of a type is taken to call each such instance property of the type, as
    /// it runs the property's initializer; a read of the property reaches it too.
    ///
    /// A call is any reference, call, read or write of a function or a variable,
    /// attributed to the definition its `calledBy` or `containedBy` relation names. A
    /// reference to a type alone — `Date` in a signature — is not a call.
    ///
    /// A call may name a member of this module the compiler made and the index defines
    /// nowhere — a raw-value enum's `rawValue`, a `CaseIterable`'s `allCases`, a
    /// `Codable`'s `init(from:)`: neither a definition nor an external, it reaches nothing.
    ///
    /// ISSUE: a stored property's initializer runs when the type is made, and when the
    /// type's initializer is implicit the index defines none to attribute that to: an
    /// `XCTestCase` subclass with `let start = Date()` and no `init` reaches `Date()` only
    /// through a read of `start`. A walk that wants every such initializer takes the
    /// definitions whose container is the class and whose kind is a property.
    init(module: String, occurrences: [IndexOccurrence]) {
        let accessKinds: IndexRoles = [.reference, .call, .read, .write]
        var defined: [String: IndexSymbol] = [:]
        var parentOf: [String: String] = [:]
        var extendedTypeOf: [String: String] = [:]
        var overridesOf: [String: Set<String>] = [:]
        var callsOf: [String: Set<String>] = [:]
        // Keyed by the inheriting symbol as the index names it, an extension's own USR for
        // a conformance an extension declares; read through `extendedTypeOf` at the end.
        var basesOf: [String: Set<String>] = [:]
        var seen: [String: IndexSymbol] = [:]

        for occurrence in occurrences {
            let symbol = occurrence.symbol
            seen[symbol.usr] = symbol
            for relation in occurrence.relations {
                seen[relation.symbol.usr] = relation.symbol
            }
            if occurrence.roles.contains(.definition) {
                defined[symbol.usr] = symbol
                for relation in occurrence.relations {
                    if relation.roles.contains(.childOf) {
                        parentOf[symbol.usr] = relation.symbol.usr
                    }
                    if relation.roles.contains(.overrideOf) {
                        overridesOf[symbol.usr, default: []].insert(relation.symbol.usr)
                    }
                }
                continue
            }
            for relation in occurrence.relations {
                if relation.roles.contains(.extendedBy) {
                    extendedTypeOf[relation.symbol.usr] = symbol.usr
                }
                if relation.roles.contains(.baseOf) {
                    basesOf[relation.symbol.usr, default: []].insert(symbol.usr)
                }
            }
            guard !occurrence.roles.isDisjoint(with: accessKinds),
                  symbol.kind.isFunctionLike || symbol.kind.isVariable else {
                continue
            }
            for relation in occurrence.relations where !relation.roles.isDisjoint(with: [.calledBy, .containedBy]) {
                callsOf[relation.symbol.usr, default: []].insert(symbol.usr)
            }
        }

        // The type a definition is a member of: an accessor's property's type, and an
        // extension's extended type, which may be another module's.
        func container(of usr: String) -> String? {
            var parent = parentOf[usr]
            if let property = parent, defined[property]?.kind.isVariable == true {
                parent = parentOf[property]
            }
            if let parentUSR = parent, let extended = extendedTypeOf[parentUSR] {
                parent = extended
            }
            return parent
        }

        // Every walk below is sorted: the value sorts what it is given, but a walk in a
        // dictionary's own order is one this codebase never leaves for a reader to check.
        let definedSymbols = defined.sorted { $0.key < $1.key }.map(\.value)
        let bodies = definedSymbols.filter { symbol in
            symbol.kind.isFunctionLike || (symbol.kind.isVariable && !(callsOf[symbol.usr] ?? []).isEmpty)
        }
        let containers = Dictionary(uniqueKeysWithValues: bodies.map { ($0.usr, container(of: $0.usr)) })
        // Each type's initializers run its instance properties' initializers.
        var initializedBy: [String: Set<String>] = [:]
        for body in bodies where body.kind == .instanceProperty {
            if let owner = containers[body.usr] ?? nil {
                initializedBy[owner, default: []].insert(body.usr)
            }
        }

        let definitions = bodies.map { body -> Definition in
            let owner = containers[body.usr] ?? nil
            var calls = callsOf[body.usr] ?? []
            if body.kind == .constructor, let owner {
                calls.formUnion(initializedBy[owner] ?? [])
            }
            return Definition(symbol:    SwiftSymbolNames.symbol(body),
                              container: owner,
                              calls:     calls.sorted(),
                              overrides: (overridesOf[body.usr] ?? []).sorted())
        }

        var typeBases: [String: Set<String>] = [:]
        for (inheritor, bases) in basesOf.sorted(by: { $0.key < $1.key }) {
            typeBases[extendedTypeOf[inheritor] ?? inheritor, default: []].formUnion(bases)
        }
        let types = definedSymbols.filter(\.kind.isNominalType).map { type in
            TypeDefinition(symbol: SwiftSymbolNames.symbol(type), bases: (typeBases[type.usr] ?? []).sorted())
        }

        var externalUSRs = Set<String>()
        for (_, calls) in callsOf.sorted(by: { $0.key < $1.key }) {
            externalUSRs.formUnion(calls.filter { defined[$0] == nil })
        }
        // Less what the compiler made for this module and the index defines nowhere — an
        // enum's `rawValue` and `allCases`, a memberwise initializer: in this module, so not
        // the project list's to classify, and with no body the index shows.
        let externals = externalUSRs.sorted().compactMap { seen[$0] }.map(SwiftSymbolNames.symbol).filter { $0.module != module }

        self.init(module: module, types: types, definitions: definitions, externals: externals)
    }
}

// MARK: - Names

/// The module and the readable name of a symbol, from its USR and the name the index gives
/// it. For a person reading a walk's verdict and a project's list: the walk matches USRs,
/// never these.
enum SwiftSymbolNames {

    static func symbol(_ indexSymbol: IndexSymbol) -> SwiftCallGraph.Symbol {
        let demangledText = demangled(usr: indexSymbol.usr)
        return SwiftCallGraph.Symbol(usr:           indexSymbol.usr,
                                     module:        module(usr: indexSymbol.usr, demangled: demangledText),
                                     qualifiedName: qualifiedName(usr: indexSymbol.usr, indexName: indexSymbol.name,
                                                                  demangled: demangledText))
    }

    /// The Swift runtime's reading of a Swift USR's mangled name, `s:10Foundation4DateVACycfc`
    /// as `Foundation.Date.init() -> Foundation.Date`; nil for a C or Objective-C USR.
    static func demangled(usr: String) -> String? {
        guard usr.hasPrefix("s:"), !usr.hasPrefix("s:e:") else {
            return nil
        }
        let mangled = "$s" + usr.dropFirst(2)
        let text = mangled.withCString { characters -> String? in
            guard let readable = swift_demangle(characters, strlen(characters), nil, nil, 0) else {
                return nil
            }
            defer { free(readable) }
            return String(cString: readable)
        }
        // The demangler hands back what it cannot read unchanged.
        return text == mangled ? nil : text
    }

    /// The module a Swift USR names first, as the demangler spells it — `Swift` for the
    /// standard library's shorthand `s:Si`, `s:s5print…` — or the module a Clang USR
    /// names, `c:@M@Foundation`, `c:@CM@Foundation@@objc(cs)NSFileManager…`. Nil for a C or
    /// Objective-C USR that names none — `c:objc(cs)NSProcessInfo`, `c:@AVFormatIDKey` — and
    /// for an imported C declaration, which the demangler places in `__C`.
    static func module(usr: String, demangled demangledText: String?) -> String? {
        for prefix in ["c:@M@", "c:@CM@"] where usr.hasPrefix(prefix) {
            return usr.dropFirst(prefix.count).split(separator: "@").first.map(String.init)
        }
        guard let demangledText else {
            return nil
        }
        var text = Substring(demangledText)
        dropQualifiers(&text)
        if text.hasPrefix("(extension in ") {
            return text.dropFirst("(extension in ".count).split(separator: ")").first.map(String.init)
        }
        let module = String(text.prefix { $0 != "." && $0 != "(" && $0 != " " && $0 != "<" })
        return module.isEmpty || module == "__C" ? nil : module
    }

    /// `Date.init()`, `Stamp.label.getter`, `print(_:separator:terminator:)`: the index's
    /// name for the symbol, an accessor's turned around, after the types the demangled name
    /// places it in, less the module.
    ///
    /// The demangled name is cut where the symbol's own name begins, which the index's name
    /// says: an operator may hold a `.`, so the dots alone cannot. A generic clause and a
    /// private declaration's discriminator are left out. A name the demangler does not
    /// place — a C function — is the index's name alone; an Objective-C member is placed in
    /// the class its USR names.
    static func qualifiedName(usr: String, indexName: String, demangled demangledText: String?) -> String {
        var displayName = indexName
        var baseName = String(indexName.prefix { $0 != "(" })
        if let colon = indexName.firstIndex(of: ":"),
           indexName.firstIndex(of: "(").map({ colon < $0 }) ?? true {
            // `getter:label`, `setter:subscript(_:)`.
            let accessor = indexName[..<colon]
            let property = indexName[indexName.index(after: colon)...]
            displayName = "\(property).\(accessor)"
            baseName = String(property.prefix { $0 != "(" })
        }
        let context = demangledText.map { contextPath(demangled: $0, baseName: baseName) }
                   ?? objectiveCClass(usr: usr) ?? ""
        return context.isEmpty ? displayName : "\(context).\(displayName)"
    }

    /// The types around the symbol in a demangled name: `Foundation.Date.init() -> …` with
    /// `init` is `Date`.
    private static func contextPath(demangled demangledText: String, baseName: String) -> String {
        var text = Substring(demangledText)
        dropQualifiers(&text)
        if text.hasPrefix("(extension in "), let close = text.firstIndex(of: ":") {
            text = text[text.index(after: close)...]
        }
        // The dotted path, up to the signature, with generic clauses left out. A `>` after a
        // `-` is an arrow inside a clause, not its end.
        var path = ""
        var depth = 0
        var previous: Character = " "
        for character in privateNamesRead(text) {
            switch character {
            case "<":
                depth += 1
            case ">" where previous != "-" && depth > 0:
                depth -= 1
            case "(" where depth == 0, " " where depth == 0:
                return contextPath(path: path, baseName: baseName)
            default:
                if depth == 0 {
                    path.append(character)
                }
            }
            previous = character
        }
        return contextPath(path: path, baseName: baseName)
    }

    private static func contextPath(path: String, baseName: String) -> String {
        guard !baseName.isEmpty else {
            return ""
        }
        // The last place the name stands as a whole component: `Demo.Stamp.label.getter`
        // with `label` is `Demo.Stamp`.
        var searchEnd = path.endIndex
        while let found = path.range(of: "." + baseName, options: .backwards, range: path.startIndex..<searchEnd) {
            let after = found.upperBound
            if after == path.endIndex || path[after] == "." {
                let components = path[..<found.lowerBound].split(separator: ".")
                return components.dropFirst().joined(separator: ".")
            }
            searchEnd = found.lowerBound
        }
        return ""
    }

    /// `static`, `class` and the like before the name.
    private static func dropQualifiers(_ text: inout Substring) {
        for qualifier in ["static ", "class "] where text.hasPrefix(qualifier) {
            text = text.dropFirst(qualifier.count)
        }
    }

    /// The text with each private declaration's `(secret in _2AEE…)` read as `secret`.
    private static func privateNamesRead(_ text: Substring) -> String {
        text.replacingOccurrences(of: #"\(([^ ()]+) in _[0-9A-F]+\)"#, with: "$1", options: .regularExpression)
    }

    /// The class or protocol an Objective-C member's USR names it in: `NSProcessInfo` for
    /// `c:objc(cs)NSProcessInfo(cm)processInfo`, and `StampTests` for a Swift method of an
    /// `NSObject` subclass, which has a USR of that kind too —
    /// `c:@M@Demo@objc(cs)StampTests(im)testLabel`. Nil for the class itself and anything else.
    private static func objectiveCClass(usr: String) -> String? {
        for marker in ["objc(cs)", "objc(pl)"] {
            guard let markerRange = usr.range(of: marker) else {
                continue
            }
            let rest = usr[markerRange.upperBound...]
            guard let memberStart = rest.firstIndex(of: "(") else {
                return nil
            }
            return String(rest[..<memberStart])
        }
        return nil
    }
}
