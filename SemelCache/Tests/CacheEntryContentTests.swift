// CacheEntryContentTests.swift
// SemelCacheTests
//
// An entry's content as the index's rows keep it: compressed where that makes it smaller,
// as it is behind the header where it does not, and given back to every reader as the bytes
// that were saved. A row whose content is not in that form is no entry. The stored column is
// read with SQL, beside the store, because what is on disk is what these tests are about.

import Foundation
import GRDB
import SemelCache
import SemelNodeKit
import XCTest

final class CacheEntryContentTests: XCTestCase {

    /// The mark an entry's content starts with on disk, spelled out rather than read from
    /// the code, so that a change to it fails here: every index on disk would turn into
    /// misses.
    private let mark = Data("semelent".utf8)
    /// The mark, the form's byte and the length as eight bytes.
    private let headerLength = 17

    // MARK: - Round trips

    /// An entry's spec table repeats its rows' shape over and over, which is what makes the
    /// index large and what LZFSE takes out.
    func test_anEntrysContentIsKeptCompressedAndGivenBackAsItWasSaved() throws {
        let database = try CacheIndexDatabase()
        let store    = SQLiteCacheStore(database: database)
        let entry    = repetitiveEntry(rows: 300)
        let saved    = try entry.encoded()
        let key      = try entry.cacheKey()

        try store.put(entry, cost: 10, objects: [])

        let stored = try storedContent(key, in: database)
        XCTAssertEqual(stored.prefix(mark.count), mark)
        XCTAssertEqual(stored[mark.count], 1, "LZFSE")
        XCTAssertLessThan(stored.count, saved.count / 4, "\(saved.count) bytes of JSON kept in \(stored.count)")

        XCTAssertEqual(try store.content(hash: key), saved)
        XCTAssertEqual(try store.entry(forKey: key)?.encoded(), saved)
        XCTAssertEqual(try store.selectAllContent(), [saved])
        XCTAssertEqual(try store.select(hash: key)?.content, saved)
        XCTAssertEqual(try store.selectAll().map(\.content), [saved])
        XCTAssertEqual(try store.indexRows().entries.map(\.length), [stored.count], "the length on disk")
        withExtendedLifetime(database) {}
    }

    /// Random bytes do not shrink, so they are kept as they came, behind the header that
    /// says so.
    func test_contentThatDoesNotShrinkIsKeptAsItIsBehindTheHeader() throws {
        let database = try CacheIndexDatabase()
        let store    = SQLiteCacheStore(database: database)
        var generator = SystemRandomNumberGenerator()
        let noise = Data((0..<4_096).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let key   = String(repeating: "a", count: 64)

        try store.save(hash: key, nodeType: "SampleTool", cost: 1, content: noise, objects: [])

        let stored = try storedContent(key, in: database)
        XCTAssertEqual(stored.count, headerLength + noise.count, "a header and the bytes, nothing else")
        XCTAssertEqual(stored.prefix(mark.count), mark)
        XCTAssertEqual(stored[mark.count], 0, "as it is")
        XCTAssertEqual(stored.suffix(noise.count), noise)
        XCTAssertEqual(try store.content(hash: key), noise)
        withExtendedLifetime(database) {}
    }

    // MARK: - A row in another form

    /// A row an index wrote before its content was compressed holds the entry's JSON as it
    /// is. It is no entry: every reader misses, and the next save under its key replaces it.
    func test_aRowWithoutTheHeaderIsAMissUntilItsKeyIsSavedAgain() throws {
        let database = try CacheIndexDatabase()
        let store    = SQLiteCacheStore(database: database)
        let entry    = repetitiveEntry(rows: 3)
        let saved    = try entry.encoded()
        let key      = try entry.cacheKey()
        try store.put(entry, cost: 10, objects: [CachedObject(hash: "0a", bytes: 100)])
        try database.write { connection in
            try connection.execute(sql: "UPDATE CacheEntry SET content = ? WHERE hash = ?", arguments: [saved, key])
        }

        XCTAssertNil(try store.content(hash: key))
        XCTAssertNil(try store.entry(forKey: key))
        XCTAssertEqual(try store.selectAllContent(), [], "it refers to nothing")
        XCTAssertEqual(try store.select(hash: key)?.content, Data(), "listed, with no content")
        XCTAssertEqual(try store.count(), 1, "still a row, which eviction can take")
        XCTAssertEqual(try store.account().bytes, 100, "its objects still counted")

        try store.put(entry, cost: 10, objects: [CachedObject(hash: "0a", bytes: 100)])
        XCTAssertEqual(try store.content(hash: key), saved)
        XCTAssertEqual(try store.account().bytes, 100)
        withExtendedLifetime(database) {}
    }

    // MARK: - Helpers

    /// An entry whose spec table has `rows` rows of one shape, as a preprocessor's has one
    /// folder per header search path.
    private func repetitiveEntry(rows count: Int) -> ProcessCacheEntry {
        var rows: [String: GraphSpecTable.Row] = [:]
        var references: [String: GraphSpecTable.Reference] = [:]
        for index in 0..<count {
            let identity = Sha256.hash(Data("row \(index)".utf8))
            let parent   = GraphSpecTable.Reference(identity: Sha256.hash(Data("parent \(index)".utf8)), outputPort: nil)
            rows[identity] = GraphSpecTable.Row(typeName: "Folder",
                                                properties: [GraphSpecProperty(key: "path", value: "input:/include/\(index)")],
                                                inputs: [GraphSpecTable.Port(portName: "parent",
                                                                             wires: [GraphSpecTable.Wire(name: "up", source: parent)])])
            references["include/\(index)"] = GraphSpecTable.Reference(identity: identity, outputPort: "manifest")
        }
        let material = CacheKeyMaterial(nodeType: "SampleTool",
                                        implementationVersion: 1,
                                        properties: [CacheKeyProperty(key: "path", value: "src/main.c")],
                                        fingerprint: nil,
                                        inputs: [CacheKeyEntry(port: "input", wire: "src/main.c",
                                                               value: .value(Sha256.hash(Data("main".utf8))))])
        return ProcessCacheEntry(outputValues: ["output": .value(Sha256.hash(Data("object".utf8)))],
                                 specTable: GraphSpecTable(inputWireSpecs: ["headers": references], rows: rows),
                                 keyMaterial: material)
    }

    private func storedContent(_ key: String, in database: CacheIndexDatabase) throws -> Data {
        try XCTUnwrap(try database.read { connection in
            try Data.fetchOne(connection, sql: "SELECT content FROM CacheEntry WHERE hash = ?", arguments: [key])
        })
    }
}
