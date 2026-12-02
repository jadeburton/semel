//
//  SwiftIndexStore.swift
//  SemelSwift
//
//  Reads what a compile wrote with `-index-store-path`: the occurrences of one module's
//  symbols, through the toolchain's libIndexStore (B-172). What they mean is
//  `SwiftCallGraph.init(module:occurrences:)`'s; this file only gets them out.
//
//  The store is the compiler's own format, read through the compiler's own library rather
//  than parsed here: its layout changes with the toolchain, and the library that wrote it
//  reads it. The library is the one beside the swiftc that ran, so the two always agree,
//  and its bytes are in the compile's key when the graph is asked for
//  (`SwiftCompiler.cacheKeyMaterial`).
//

import Foundation
import SemelCIndexStore

// MARK: - What the store holds

/// One symbol as the index names it.
struct IndexSymbol: Hashable {
    let usr: String
    let name: String
    let kind: IndexSymbolKind
    let subkind: Int32
}

/// The symbol kinds of `indexstore_symbol_kind_t` this package tells apart; every other one
/// reads as `other`.
enum IndexSymbolKind: Int32 {
    case other              = 0
    case module             = 1
    case enumeration        = 5
    case structure          = 6
    case classType          = 7
    case protocolType       = 8
    case extensionType      = 9
    case typeAlias          = 11
    case function           = 12
    case variable           = 13
    case field              = 14
    case enumConstant       = 15
    case instanceMethod     = 16
    case classMethod        = 17
    case staticMethod       = 18
    case instanceProperty   = 19
    case classProperty      = 20
    case staticProperty     = 21
    case constructor        = 22
    case destructor         = 23
    case conversionFunction = 24
    case parameter          = 25

    init(indexValue: Int32) {
        self = IndexSymbolKind(rawValue: indexValue) ?? .other
    }

    /// A body of code: what a call can reach. Accessors are methods or functions with an
    /// accessor subkind, so they are here too.
    var isFunctionLike: Bool {
        switch self {
        case .function, .instanceMethod, .classMethod, .staticMethod, .constructor, .destructor, .conversionFunction:
            return true
        default:
            return false
        }
    }

    /// A stored or computed value: what a read or a write reaches, and what an initializer
    /// expression belongs to.
    var isVariable: Bool {
        switch self {
        case .variable, .field, .instanceProperty, .classProperty, .staticProperty:
            return true
        default:
            return false
        }
    }

    /// A type a `TypeDefinition` describes. Not an extension, whose members and bases are
    /// the extended type's.
    var isNominalType: Bool {
        switch self {
        case .enumeration, .structure, .classType, .protocolType:
            return true
        default:
            return false
        }
    }
}

/// The roles of `indexstore_symbol_role_t`: what an occurrence is, and in a relation, what
/// the related symbol is to it.
struct IndexRoles: OptionSet, Hashable {
    let rawValue: UInt64

    static let declaration = IndexRoles(rawValue: 1 << 0)
    static let definition  = IndexRoles(rawValue: 1 << 1)
    static let reference   = IndexRoles(rawValue: 1 << 2)
    static let read        = IndexRoles(rawValue: 1 << 3)
    static let write       = IndexRoles(rawValue: 1 << 4)
    static let call        = IndexRoles(rawValue: 1 << 5)
    static let dynamic     = IndexRoles(rawValue: 1 << 6)
    static let implicit    = IndexRoles(rawValue: 1 << 8)

    static let childOf     = IndexRoles(rawValue: 1 << 9)
    static let baseOf      = IndexRoles(rawValue: 1 << 10)
    static let overrideOf  = IndexRoles(rawValue: 1 << 11)
    static let receivedBy  = IndexRoles(rawValue: 1 << 12)
    static let calledBy    = IndexRoles(rawValue: 1 << 13)
    static let extendedBy  = IndexRoles(rawValue: 1 << 14)
    static let accessorOf  = IndexRoles(rawValue: 1 << 15)
    static let containedBy = IndexRoles(rawValue: 1 << 16)
}

/// One related symbol of an occurrence, and what it is to it.
struct IndexRelation: Hashable {
    let roles: IndexRoles
    let symbol: IndexSymbol
}

/// One place a symbol is named: defined, called, read, inherited from.
struct IndexOccurrence: Hashable {
    let symbol: IndexSymbol
    let roles: IndexRoles
    let relations: [IndexRelation]
}

// MARK: - Errors

enum SwiftIndexStoreError: Error, CustomStringConvertible, Equatable {
    /// The swiftc a compile ran is not a file this process can find the toolchain of: a
    /// runner with no path, as a test's recording one.
    case compilerPathUnknown(tool: String)
    /// No libIndexStore beside the compiler, or one that would not load.
    case libraryUnloadable(path: String, reason: String)
    /// The store the compile wrote, or a unit or a record in it, could not be read.
    case storeUnreadable(item: String, reason: String)

    var description: String {
        switch self {
        case .compilerPathUnknown(let tool):
            return "the call graph needs libIndexStore beside the compiler, and the runner of \(tool) names no path to find it by"
        case .libraryUnloadable(let path, let reason):
            return "libIndexStore could not be loaded from \(path): \(reason)"
        case .storeUnreadable(let item, let reason):
            return "the index store the compile wrote could not be read (\(item)): \(reason)"
        }
    }
}

// MARK: - The library

/// libIndexStore, loaded once per path for the life of the process.
final class IndexStoreLibrary {
    let path: String
    fileprivate let functions: semel_indexstore_functions_t

    private init(path: String, functions: semel_indexstore_functions_t) {
        self.path = path
        self.functions = functions
    }

    /// Where a toolchain keeps the library: `usr/lib` of the toolchain whose `usr/bin` holds
    /// the compiler, symlinks resolved — `swiftc` is a link to `swift-frontend`, and Xcode's
    /// `/usr/bin` shims are not in a toolchain at all.
    static func path(besideCompilerAt compilerPath: String) -> String {
        URL(fileURLWithPath: compilerPath).resolvingSymlinksInPath()
            .deletingLastPathComponent()   // bin
            .deletingLastPathComponent()   // usr
            .appendingPathComponent("lib/libIndexStore.dylib").path
    }

    private static let lock = NSLock()
    private static var loadedByPath: [String: IndexStoreLibrary] = [:]

    /// The library at `path`, loaded on first use.
    static func loaded(at path: String) throws -> IndexStoreLibrary {
        try lock.withLock {
            if let known = loadedByPath[path] {
                return known
            }
            var failure: UnsafePointer<CChar>?
            guard let table = semel_indexstore_load(path, &failure) else {
                throw SwiftIndexStoreError.libraryUnloadable(path: path, reason: failure.map { String(cString: $0) } ?? "no reason given")
            }
            let library = IndexStoreLibrary(path: path, functions: table.pointee)
            loadedByPath[path] = library
            return library
        }
    }

    // MARK: Reading

    /// Every occurrence in the records of `module`'s sources in the store at `storePath`, in
    /// the order of the records' names and then the order each record holds them.
    ///
    /// The records are found as files, under the store's `records` folders, rather than
    /// through the units that name them: a whole-module typecheck writes one unit per
    /// source under one name, the output it does not have, so each unit replaces the last
    /// and the store's units name the last source's record alone, while every record is
    /// there. A record a unit of another module, a module unit or a system unit names is
    /// left out: what an imported module defines is not this module's code.
    func occurrences(inStoreAt storePath: String, module: String) throws -> [IndexOccurrence] {
        var error: indexstore_error_t?
        guard let store = functions.store_create(storePath, &error) else {
            throw SwiftIndexStoreError.storeUnreadable(item: "the store", reason: describe(error))
        }
        defer { functions.store_dispose(store) }

        let unitNames = StringCollector()
        _ = functions.store_units_apply_f(store, 1, Unmanaged.passUnretained(unitNames).toOpaque()) { context, name in
            guard let context else {
                return false
            }
            Unmanaged<StringCollector>.fromOpaque(context).takeUnretainedValue().strings.append(IndexStoreLibrary.string(name))
            return true
        }
        var othersRecords = Set<String>()
        for unitName in unitNames.strings {
            othersRecords.formUnion(try recordsOfAnotherModule(unit: unitName, in: store, module: module))
        }

        var occurrences: [IndexOccurrence] = []
        for recordName in Self.recordNames(inStoreAt: storePath).subtracting(othersRecords).sorted() {
            occurrences += try self.occurrences(ofRecord: recordName, in: store)
        }
        return occurrences
    }

    /// The name of every record file in the store: `<source>-<hash>`, in a folder of its
    /// hash's last letters below a `records` folder of the format's version folder.
    static func recordNames(inStoreAt storePath: String) -> Set<String> {
        let root = URL(fileURLWithPath: storePath)
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return []
        }
        var names = Set<String>()
        for case let item as URL in enumerator where (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            if item.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "records" {
                names.insert(item.lastPathComponent)
            }
        }
        return names
    }

    /// The record names of the unit, when it is not one of `module`'s compiled sources.
    private func recordsOfAnotherModule(unit unitName: String, in store: indexstore_t, module: String) throws -> [String] {
        var error: indexstore_error_t?
        guard let unit = functions.unit_reader_create(store, unitName, &error) else {
            throw SwiftIndexStoreError.storeUnreadable(item: "unit \(unitName)", reason: describe(error))
        }
        defer { functions.unit_reader_dispose(unit) }
        guard Self.string(functions.unit_reader_get_module_name(unit)) != module
              || functions.unit_reader_is_module_unit(unit)
              || functions.unit_reader_is_system_unit(unit) else {
            return []
        }
        let collector = DependencyCollector(functions: functions)
        _ = functions.unit_reader_dependencies_apply_f(unit, Unmanaged.passUnretained(collector).toOpaque()) { context, dependency in
            guard let context, let dependency else {
                return false
            }
            let collector = Unmanaged<DependencyCollector>.fromOpaque(context).takeUnretainedValue()
            if collector.functions.unit_dependency_get_kind(dependency) == INDEXSTORE_UNIT_DEPENDENCY_RECORD {
                collector.strings.append(IndexStoreLibrary.string(collector.functions.unit_dependency_get_name(dependency)))
            }
            return true
        }
        return collector.strings
    }

    private func occurrences(ofRecord recordName: String, in store: indexstore_t) throws -> [IndexOccurrence] {
        var error: indexstore_error_t?
        guard let record = functions.record_reader_create(store, recordName, &error) else {
            throw SwiftIndexStoreError.storeUnreadable(item: "record \(recordName)", reason: describe(error))
        }
        defer { functions.record_reader_dispose(record) }
        let collector = OccurrenceCollector(functions: functions)
        _ = functions.record_reader_occurrences_apply_f(record, Unmanaged.passUnretained(collector).toOpaque()) { context, occurrence in
            guard let context, let occurrence else {
                return false
            }
            Unmanaged<OccurrenceCollector>.fromOpaque(context).takeUnretainedValue().collect(occurrence)
            return true
        }
        return collector.occurrences
    }

    private func describe(_ error: indexstore_error_t?) -> String {
        guard let error else {
            return "no reason given"
        }
        defer { functions.error_dispose(error) }
        guard let text = functions.error_get_description(error) else {
            return "no reason given"
        }
        return String(cString: text)
    }

    fileprivate static func string(_ reference: indexstore_string_ref_t) -> String {
        guard let data = reference.data, reference.length > 0 else {
            return ""
        }
        let bytes = UnsafeRawBufferPointer(start: UnsafeRawPointer(data), count: reference.length)
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: - Collectors

// What the library's callbacks write into. A C function pointer captures nothing, so each
// callback is handed one of these as its context and finds the functions through it.

private final class StringCollector {
    var strings: [String] = []
}

private final class DependencyCollector {
    let functions: semel_indexstore_functions_t
    var strings: [String] = []

    init(functions: semel_indexstore_functions_t) {
        self.functions = functions
    }
}

private final class OccurrenceCollector {
    let functions: semel_indexstore_functions_t
    var occurrences: [IndexOccurrence] = []
    var relations: [IndexRelation] = []

    init(functions: semel_indexstore_functions_t) {
        self.functions = functions
    }

    func symbol(_ symbol: indexstore_symbol_t?) -> IndexSymbol {
        IndexSymbol(usr:     IndexStoreLibrary.string(functions.symbol_get_usr(symbol)),
                    name:    IndexStoreLibrary.string(functions.symbol_get_name(symbol)),
                    kind:    IndexSymbolKind(indexValue: Int32(functions.symbol_get_kind(symbol))),
                    subkind: Int32(functions.symbol_get_subkind(symbol)))
    }

    func collect(_ occurrence: indexstore_occurrence_t) {
        relations = []
        _ = functions.occurrence_relations_apply_f(occurrence, Unmanaged.passUnretained(self).toOpaque()) { context, relation in
            guard let context, let relation else {
                return false
            }
            let collector = Unmanaged<OccurrenceCollector>.fromOpaque(context).takeUnretainedValue()
            collector.relations.append(IndexRelation(roles:  IndexRoles(rawValue: collector.functions.symbol_relation_get_roles(relation)),
                                                     symbol: collector.symbol(collector.functions.symbol_relation_get_symbol(relation))))
            return true
        }
        occurrences.append(IndexOccurrence(symbol:    symbol(functions.occurrence_get_symbol(occurrence)),
                                           roles:     IndexRoles(rawValue: functions.occurrence_get_roles(occurrence)),
                                           relations: relations))
    }
}
