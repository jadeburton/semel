// CacheObjectStore.swift
// SemelCacheServer
//
// The shared cache's objects on disk, compressed. A cache server keeps every object it is
// sent for as long as an entry holds it, and most of those bytes are linked executables and
// compiler outputs, which LZFSE makes three to four times smaller; disk is what a cache's
// limit protects, so the server keeps them that way.
//
// The files are in the node kit's layout, `<home>/objects/<2 hex>/<hash>`, written through
// its `DataObjectStore`, which brings the atomic write and the shards. Only the bytes in a
// file differ from the engine's store: a header, then the object as it was sent or
// compressed — `CompressedBytes`, which the index's rows use for an entry's content too. The
// engine's own store never compresses — it places its objects into build
// folders as clones, which share blocks only with a file that holds the bytes as they are —
// so this is the server's alone.
//
// An object's name is still the hash of its own bytes, and the wire still carries those:
// what is compressed is how the file holds them, never what a client sends or receives.

import Foundation
import SemelCache
import SemelNodeKit

/// An object's file as the store lists it.
public struct CacheObjectFile: Equatable {
    public let hash: DataObjectHash
    /// What the file takes on disk.
    public let storedBytes: Int
    /// The object's own length, as its header gives it; nil for a file this store did not
    /// write, which it cannot read back.
    public let objectBytes: Int?
}

/// A file that does not give back the object it is filed as. Never wrong bytes: whatever
/// the damage, the read fails and the server answers a miss.
public enum CacheObjectReadError: Error, Equatable, CustomStringConvertible {
    /// No header this store writes at the start of the file.
    case notAnObjectFile(path: String)
    /// The file gave back more or fewer bytes than its header says the object has: cut
    /// short, or not in the form the header names.
    case lengthMismatch(path: String, objectLength: Int, readLength: Int)
    /// What the file gave back hashes to something other than its name.
    case corrupted(path: String, expected: DataObjectHash, actual: DataObjectHash)

    public var description: String {
        switch self {
        case .notAnObjectFile(let path):
            return "\(path) is not an object file of a cache server"
        case .lengthMismatch(let path, let objectLength, let readLength):
            return "\(path) gave back \(readLength) bytes for an object of \(objectLength)"
        case .corrupted(let path, let expected, let actual):
            return "\(path) is filed as \(expected) but gives back bytes that hash to \(actual)"
        }
    }
}

public struct CacheObjectStore {

    /// The header and codec every file is written in. A mark of its own, so that an
    /// entry's content (`CompressedBytes.entryContent`) dropped among the objects is not
    /// read as one.
    static let fileFormat = CompressedBytes(mark: "semelobj")

    private let files: DataObjectStore

    public init(storeRoot: URL) {
        files = DataObjectStore(storeRoot: storeRoot)
    }

    /// Every file in the store, with what it takes on disk and, from its header, the
    /// length of its object. Reads the first bytes of each file, not the whole.
    public func objects() -> [CacheObjectFile] {
        files.objects().map { file in
            let header = files.prefix(ofHash: file.hash, count: Self.fileFormat.headerLength)
                .flatMap { Self.fileFormat.header(atStartOf: $0) }
            return CacheObjectFile(hash: file.hash, storedBytes: file.size, objectBytes: header?.length)
        }
    }

    /// Writes `object` under `hash`, compressed when that makes it smaller, and says what
    /// its file takes on disk. Not checked against the hash: the caller has.
    public func store(hash: DataObjectHash, object: Data) throws -> Int {
        let file = Self.fileFormat.packed(object)
        try files.store(hash: hash, content: file)
        return file.count
    }

    /// The object filed under `hash`, as it was stored and checked against its name, or
    /// nil when no file is. Throws when the file does not give the object back.
    ///
    /// Hashed again on the way out because a damaged compressed file does not always fail
    /// to decode: LZFSE carries no checksum, so a flipped bit can decode to the right
    /// length and the wrong bytes. A hash of 100 MB costs under a tenth of a second, beside
    /// a fifth for the decode.
    public func read(hash: DataObjectHash) throws -> Data? {
        let url = files.objectURL(hash: hash)
        guard let file = try? Data(contentsOf: url, options: .alwaysMapped) else {
            return nil
        }
        let object: Data
        do {
            object = try Self.fileFormat.unpacked(file)
        } catch CompressedBytesError.noHeader {
            throw CacheObjectReadError.notAnObjectFile(path: url.path)
        } catch CompressedBytesError.lengthMismatch(let expected, let decoded) {
            throw CacheObjectReadError.lengthMismatch(path: url.path, objectLength: expected, readLength: decoded)
        }
        let actual = Sha256.hash(object)
        guard actual == hash else {
            throw CacheObjectReadError.corrupted(path: url.path, expected: hash, actual: actual)
        }
        return object
    }

    public func remove(hash: DataObjectHash) throws {
        try files.remove(hash: hash)
    }
}
