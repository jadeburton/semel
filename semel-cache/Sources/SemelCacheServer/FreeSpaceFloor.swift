// FreeSpaceFloor.swift
// SemelCacheServer
//
// The free space a cache server keeps on the volume that holds its home. The limit counts
// the bytes the entries hold and never looks at the disk, so a developer Mac whose disk is
// filling with other things would never make the cache give any back. The floor does look:
// below it the server trims, down to what lets the volume have that much free again.
//
// The server's object files are its own copies, so trimming frees the disk byte for byte.
// The engine's object store shares blocks with build folders through APFS clones, which is
// why `keep-free` is a setting of the server and the engine's own limit has no such floor.

import Foundation
import SemelNodeKit

/// Where a server reads how much of a volume is free, so a test can say instead.
public protocol VolumeSpace {
    /// The bytes free on the volume, or nil when it cannot be read.
    func freeBytes() -> Int?
}

/// The volume holding `folder`, read from the file system.
public struct FolderVolumeSpace: VolumeSpace {

    public let folder: URL

    public init(folder: URL) {
        self.folder = folder
    }

    /// What the system says is available for important usage, which counts the space it would
    /// free by purging its own caches; the plain figure when it gives none.
    public func freeBytes() -> Int? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? folder.resourceValues(forKeys: keys) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return Int(important)
        }
        return values.volumeAvailableCapacity
    }
}

/// How much a server keeps free, and how it finds out how much is.
public struct FreeSpaceFloor {

    /// The free space the server keeps.
    public let keepFree: ByteCount
    public let volume: VolumeSpace
    /// How long a reading of the volume is used before the next one: a put does not ask the
    /// file system, and the disk changes for reasons outside the server at a pace a few
    /// seconds do not matter to.
    public let readingInterval: TimeInterval
    /// The seconds since some fixed moment, only ever subtracted from another reading of
    /// itself. A closure so a test moves it by hand. The server may read a clock; the engine
    /// may not.
    public let now: () -> TimeInterval

    public init(keepFree: ByteCount, volume: VolumeSpace, readingInterval: TimeInterval, now: @escaping () -> TimeInterval) {
        self.keepFree        = keepFree
        self.volume          = volume
        self.readingInterval = readingInterval
        self.now             = now
    }

    /// The floor of a server whose home is `home`, read from its volume.
    public init(keepFree: ByteCount, home: URL) {
        self.init(keepFree: keepFree, volume: FolderVolumeSpace(folder: home), readingInterval: Self.defaultReadingInterval,
                  now: { ProcessInfo.processInfo.systemUptime })
    }

    public static let defaultReadingInterval: TimeInterval = 5
}
