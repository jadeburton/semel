// CacheServerFreeSpaceTests.swift
// SemelCacheServerTests
//
// The free-space floor: a store trims when the volume holding its home has less than
// `keep-free` left, as it trims when the entries pass the limit, in the same order and with
// the same hysteresis. The volume is a fake whose readings are counted, and the clock a
// number the test moves.

import Foundation
import SemelCache
import SemelCacheServer
import SemelNodeKit
import SemelProtocol
import XCTest

final class CacheServerFreeSpaceTests: CacheServerTestCase {

    private let keepFree = 1_000
    private let readingInterval: TimeInterval = 5

    /// A store whose limit is far above anything these tests hold, over `volume`, with the
    /// clock at `clock.seconds`.
    private func makeStore(over volume: FakeVolumeSpace, clock: FakeClock) throws -> CacheServerStore {
        let floor = FreeSpaceFloor(keepFree: ByteCount(bytes: keepFree), volume: volume,
                                   readingInterval: readingInterval, now: { clock.seconds })
        return try makeStore(limit: ByteCount(bytes: 1_000_000), floor: floor)
    }

    /// What each entry's object takes on disk, which is what the limit and the floor count.
    /// An incompressible object is kept as it came behind the store's 17-byte header, so one
    /// of 283 bytes is 300 on disk and the sums below stay round.
    private let objectLength = 283

    /// `objectLength` bytes of noise drawn from `seed`: the same bytes every run, since an
    /// object a codec happens to shorten by a few bytes would move every sum below.
    private func noise(_ seed: String) -> (hash: DataObjectHash, bytes: Data) {
        var generator = SeededGenerator(seed: seed)
        let bytes = Data((0..<objectLength).map { _ in UInt8.random(in: 0...255, using: &generator) })
        return (Sha256.hash(bytes), bytes)
    }

    /// Puts an object that takes 300 bytes on disk and an entry holding it, of the given cost.
    /// The entry waits for the object's file, so the totals it moves are what the disk holds.
    private func putEntry(_ client: HandlerClient, _ seed: String, cost: Int) {
        let item = noise(seed)
        _ = client.putObject(item)
        client.store.waitForObjectFiles()
        XCTAssertEqual(client.putEntry(key(seed), cost: cost, objects: [item.hash], bytes: entryBytes(seed)), .cache(.stored))
    }

    private func putFiveEntries(_ client: HandlerClient) {
        for (index, seed) in ["a", "b", "c", "d", "e"].enumerated() {
            putEntry(client, seed, cost: (index + 1) * 10)
        }
    }

    func test_aDiskWithRoomToSpareTrimsNothingBelowTheLimit() throws {
        let volume = FakeVolumeSpace(free: 50_000)
        let store = try makeStore(over: volume, clock: FakeClock())
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)

        putFiveEntries(client)

        XCTAssertNil(store.lastTrim)
        XCTAssertEqual(store.status().entries, 5)
        XCTAssertEqual(store.status().bytes.bytes, 1_500)
    }

    /// Four entries sit in a store on a roomy disk; then the disk falls 300 bytes under the
    /// floor and a fifth is put. The store may hold the 1500 it now has plus the free space
    /// less the floor, 1500 + 700 - 1000 = 1200, and trims to nine tenths of that, 1080:
    /// the two cheapest builds per byte go, which is what `CacheEvictionPolicy` orders.
    func test_belowTheFloorTheStoreTrimsInEvictionOrderAndSaysTheDiskWasWhy() throws {
        let volume = FakeVolumeSpace(free: 50_000)
        let clock  = FakeClock()
        let store  = try makeStore(over: volume, clock: clock)
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)
        for (index, seed) in ["a", "b", "c", "d"].enumerated() {
            putEntry(client, seed, cost: (index + 1) * 10)
        }
        XCTAssertNil(store.lastTrim)
        volume.free = 700
        clock.seconds += readingInterval

        putEntry(client, "e", cost: 50)

        let trim = try XCTUnwrap(store.lastTrim)
        XCTAssertEqual(trim.reason, .diskBelowFloor(free: ByteCount(bytes: 700), floor: ByteCount(bytes: keepFree)))
        XCTAssertEqual(trim.evictions.map(\.entry.hash), [key("a").hash, key("b").hash], "the cheapest per byte go first")
        XCTAssertEqual(trim.bytesBefore.bytes, 1_500)
        XCTAssertEqual(trim.bytesAfter.bytes, 900)
        XCTAssertEqual(trim.limit.bytes, 1_080, "nine tenths of what the disk allows")
        XCTAssertGreaterThanOrEqual(trim.bytesAfter.bytes + 700, keepFree, "the held bytes and the free space reach the floor")
        XCTAssertEqual(client.send(.getEntry(key: key("a"))).0, .cache(.miss))
        XCTAssertEqual(client.send(.getEntry(key: key("e"))).0, .cache(.entry(cost: 50, objects: held(noise("e")))))
    }

    /// The reading is moved by what the trim gave back, so the puts that follow before the
    /// next reading are held to the disk as the trim left it and not to the one it found.
    func test_aTrimIsNotRepeatedByThePutsThatFollowItWithinTheInterval() throws {
        let volume = FakeVolumeSpace(free: 50_000)
        let clock  = FakeClock()
        let store  = try makeStore(over: volume, clock: clock)
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)
        for (index, seed) in ["a", "b", "c", "d"].enumerated() {
            putEntry(client, seed, cost: (index + 1) * 10)
        }
        volume.free = 700
        clock.seconds += readingInterval
        putEntry(client, "e", cost: 50)
        let firstTrim = try XCTUnwrap(store.lastTrim)

        putEntry(client, "f", cost: 60)

        XCTAssertEqual(store.lastTrim, firstTrim, "no second trim")
        XCTAssertEqual(store.status().entries, 4)
    }

    func test_theFreeSpaceIsNotReadAgainWithinItsInterval() throws {
        let volume = FakeVolumeSpace(free: 50_000)
        let clock  = FakeClock()
        let store  = try makeStore(over: volume, clock: clock)
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)
        XCTAssertEqual(volume.readings, 0, "opening a store reads nothing")

        putEntry(client, "a", cost: 10)
        putEntry(client, "b", cost: 20)
        XCTAssertEqual(volume.readings, 1)
        clock.seconds += readingInterval - 0.1
        putEntry(client, "c", cost: 30)
        XCTAssertEqual(volume.readings, 1, "still inside the interval")
        clock.seconds += 0.1
        putEntry(client, "d", cost: 40)
        XCTAssertEqual(volume.readings, 2, "the interval has passed")
    }

    func test_startingReadsTheDiskAfreshAndTrimsWhatItFindsBelowTheFloor() throws {
        let volume = FakeVolumeSpace(free: 50_000)
        let clock  = FakeClock()
        let store  = try makeStore(over: volume, clock: clock)
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)
        putFiveEntries(client)
        volume.free = 500

        try store.enforceLimits()

        let trim = try XCTUnwrap(store.lastTrim)
        XCTAssertEqual(trim.reason, .diskBelowFloor(free: ByteCount(bytes: 500), floor: ByteCount(bytes: keepFree)))
        XCTAssertEqual(trim.limit.bytes, 900, "nine tenths of the 1000 the disk allows")
        XCTAssertEqual(trim.bytesAfter.bytes, 900)
        XCTAssertEqual(volume.readings, 2, "once for the first put and once, afresh, at the start")
    }

    func test_aVolumeThatCannotBeReadIsNoFloor() throws {
        let volume = FakeVolumeSpace(free: nil)
        let store = try makeStore(over: volume, clock: FakeClock())
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)

        putFiveEntries(client)
        try store.enforceLimits()

        XCTAssertNil(store.lastTrim)
        XCTAssertEqual(store.status().entries, 5)
    }

    func test_theLimitStillTrimsOnADiskWithRoomAndSaysItWasTheLimit() throws {
        let floor = FreeSpaceFloor(keepFree: ByteCount(bytes: keepFree), volume: FakeVolumeSpace(free: 50_000),
                                   readingInterval: readingInterval, now: { 0 })
        let store = try makeStore(limit: ByteCount(bytes: 1_000), floor: floor)
        defer { store.close() }
        let client = HandlerClient(store: store, writers: .all)
        client.hello(wantsWrite: true)

        putFiveEntries(client)

        XCTAssertEqual(store.lastTrim?.reason, .limit)
    }
}

/// SplitMix64 started from a string: noise a test can make again.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: String) {
        state = seed.utf8.reduce(0x9E37_79B9_7F4A_7C15) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

/// A clock a test moves by hand.
final class FakeClock {
    var seconds: TimeInterval = 0
}
