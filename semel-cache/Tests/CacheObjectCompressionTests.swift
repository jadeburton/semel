// CacheObjectCompressionTests.swift
// SemelCacheServerTests
//
// The server's objects on disk: compressed where that makes them smaller, as they are where
// it does not, and always given back as the bytes that were put or not at all. Each test
// closes the store before it reads back, so what it gets comes from the file and not from
// the bytes a put leaves in memory while the file is written.

import Foundation
import SemelCache
import SemelCacheServer
import SemelNodeKit
import SemelProtocol
import XCTest

final class CacheObjectCompressionTests: CacheServerTestCase {

    // MARK: - Round trips

    func test_aCompressibleObjectIsStoredSmallerAndGotBackWhole() throws {
        let text = object("text", count: 1_048_576)
        try putWithEntries([text])

        XCTAssertLessThan(try fileBytes(of: text.hash).count, text.bytes.count / 10, "a megabyte of dots compresses")

        let reopened = try openStore()
        defer { reopened.close() }
        let client = readingClient(reopened)
        let (reply, body) = client.send(.getObject(hash: text.hash))
        XCTAssertEqual(reply, .cache(.object))
        XCTAssertEqual(body, text.bytes)
    }

    /// Random bytes do not shrink, so they are kept as they came, behind the header that
    /// says so.
    func test_anIncompressibleObjectIsStoredAsItIsAndGotBackWhole() throws {
        let noise = incompressibleObject(count: 65_536)
        try putWithEntries([noise])

        let file = try fileBytes(of: noise.hash)
        XCTAssertGreaterThan(file.count, noise.bytes.count, "a header and the object")
        XCTAssertLessThan(file.count, noise.bytes.count + 64, "and nothing else")
        XCTAssertEqual(file.suffix(noise.bytes.count), noise.bytes, "the object as it came")

        let reopened = try openStore()
        defer { reopened.close() }
        let (reply, body) = readingClient(reopened).send(.getObject(hash: noise.hash))
        XCTAssertEqual(reply, .cache(.object))
        XCTAssertEqual(body, noise.bytes)
    }

    /// The disk holds what the files take; a client is told and sent each object's own
    /// length. A store opened again reads both back from the files.
    func test_aStoreOpenedAgainReadsItsObjectsBackWithBothSizes() throws {
        let text  = object("text", count: 200_000)
        let noise = incompressibleObject(count: 4_096)
        try putWithEntries([text, noise])
        let onDisk = try fileBytes(of: text.hash).count + fileBytes(of: noise.hash).count

        let reopened = try openStore()
        defer { reopened.close() }
        let client = readingClient(reopened)

        XCTAssertEqual(client.send(.getEntry(key: key(text.hash))).0, .cache(.entry(cost: 10, objects: held(text))))
        XCTAssertEqual(client.send(.getEntry(key: key(noise.hash))).0, .cache(.entry(cost: 10, objects: held(noise))))
        XCTAssertEqual(reopened.status().bytes, ByteCount(bytes: onDisk))
        XCTAssertEqual(reopened.status().objectBytes, ByteCount(bytes: text.bytes.count + noise.bytes.count))
        XCTAssertLessThan(reopened.status().bytes, reopened.status().objectBytes)
    }

    /// The limit protects the disk, so it is held to what the files take: three objects
    /// that would be over it as they came are well under it as they are kept, and nothing
    /// is evicted for them.
    func test_theLimitCountsWhatTheObjectsTakeOnDisk() throws {
        let objects = ["first", "second", "third"].map { object($0, count: 600) }
        try putWithEntries(objects)

        let limit = ByteCount(bytes: 1_000)
        let reopened = try openStore(limit: limit)
        defer { reopened.close() }
        let client = HandlerClient(store: reopened, writers: .all)
        client.hello(wantsWrite: true)
        let newcomer = object("newcomer", count: 600)
        _ = client.putObject(newcomer)
        XCTAssertEqual(client.putEntry(key("newcomer"), cost: 10, objects: [newcomer.hash], bytes: entryBytes("newcomer")),
                       .cache(.stored))

        for item in objects {
            XCTAssertEqual(client.send(.getEntry(key: key(item.hash))).0, .cache(.entry(cost: 10, objects: held(item))),
                           "kept: with the newcomer, 2,400 bytes as they came and far fewer on disk")
        }
        XCTAssertLessThanOrEqual(reopened.status().bytes, limit)
        XCTAssertEqual(reopened.status().objectBytes, ByteCount(bytes: 2_400))
        XCTAssertEqual(try reopened.account().bytes, reopened.status().bytes.bytes, "eviction reads the same total")
    }

    // MARK: - Damage

    /// A flipped bit, a file cut short, or a file of the wrong kind is a miss — the client
    /// builds — and never bytes other than the object's.
    func test_aDamagedFileIsAMissAndNeverWrongBytes() throws {
        let flipped   = object("flipped", count: 100_000)
        let truncated = object("truncated", count: 100_000)
        let rawFlip   = incompressibleObject(count: 8_192)
        try putWithEntries([flipped, truncated, rawFlip])
        try damage(flipped.hash) { file in
            file[file.count / 2] ^= 0x40
        }
        try damage(truncated.hash) { file in
            file.removeLast(file.count / 2)
        }
        try damage(rawFlip.hash) { file in
            file[file.count - 100] ^= 0x01
        }

        let reopened = try openStore()
        defer { reopened.close() }
        let client = readingClient(reopened)
        for item in [flipped, truncated, rawFlip] {
            let (reply, body) = client.send(.getObject(hash: item.hash))
            XCTAssertEqual(reply, .cache(.miss), "\(item.hash) gave \(body?.count ?? 0) bytes")
            XCTAssertNil(body)
        }
    }

    /// A file the store did not write — an older home's object, kept as it came with no
    /// header — cannot be read back. The store opens without it, and without the entry that
    /// held it.
    func test_aFileWithoutTheHeaderIsDroppedWhenTheStoreOpens() throws {
        let older = object("older", count: 10_000)
        try putWithEntries([older])
        try damage(older.hash) { file in
            file = older.bytes
        }

        let reopened = try openStore()
        defer { reopened.close() }
        let client = readingClient(reopened)

        XCTAssertEqual(client.send(.getEntry(key: key(older.hash))).0, .cache(.miss))
        XCTAssertEqual(client.send(.hasObjects(hashes: [older.hash])).0, .cache(.missingObjects(hashes: [older.hash])))
        XCTAssertFalse(DataObjectStore(storeRoot: home.objectsFolder).exists(hash: older.hash), "the file went")
    }

    // MARK: - Helpers

    /// Puts each object with an entry of its own under a key named by its hash, and closes
    /// the store, which waits for every file to be written.
    private func putWithEntries(_ objects: [(hash: DataObjectHash, bytes: Data)]) throws {
        let store = try openStore()
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)
        for item in objects {
            XCTAssertEqual(client.putObject(item), .cache(.stored))
            XCTAssertEqual(client.putEntry(key(item.hash), cost: 10, objects: [item.hash], bytes: entryBytes(item.hash)),
                           .cache(.stored))
        }
        store.close()
    }

    private func readingClient(_ store: CacheServerStore) -> HandlerClient {
        let client = HandlerClient(store: store, writers: .none)
        client.hello(wantsWrite: false)
        return client
    }

    private func fileURL(of hash: DataObjectHash) -> URL {
        DataObjectStore(storeRoot: home.objectsFolder).objectURL(hash: hash)
    }

    private func fileBytes(of hash: DataObjectHash) throws -> Data {
        try Data(contentsOf: fileURL(of: hash))
    }

    /// Rewrites an object's file as `change` leaves it. The store makes its files read-only,
    /// so the file is made writable first.
    private func damage(_ hash: DataObjectHash, _ change: (inout Data) -> Void) throws {
        let url = fileURL(of: hash)
        var file = try Data(contentsOf: url)
        change(&file)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
        try file.write(to: url)
    }
}
