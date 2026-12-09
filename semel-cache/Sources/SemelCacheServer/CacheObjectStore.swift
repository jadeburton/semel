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
// compressed. The engine's own store never compresses — it places its objects into build
// folders as clones, which share blocks only with a file that holds the bytes as they are —
// so this is the server's alone.
//
// An object's name is still the hash of its own bytes, and the wire still carries those:
// what is compressed is how the file holds them, never what a client sends or receives.

import Compression
import Foundation
import SemelNodeKit

/// How a file holds its object's bytes after the header.
enum StoredObjectForm: UInt8 {
    /// As they are: an object LZFSE could not make smaller, such as one already compressed.
    case raw   = 0
    /// LZFSE, Apple's own codec: three to four times smaller on executables and compiler
    /// outputs, and decoded at about 500 MB/s, so a 100 MB executable comes back in a fifth
    /// of a second. LZMA is smaller still, a sixth, but takes 50 s to encode one and over
    /// half a second to decode it; zlib and Brotli are no smaller and decode slower.
    case lzfse = 1
}

/// The first bytes of every file the store writes: a mark that says the file is one of this
/// store's, the form the object follows in, and the object's own length. A reader never
/// guesses: a file without the mark is not an object this store can read back, and the
/// length is what the decoder is held to.
struct StoredObjectHeader: Equatable {
    static let mark = Array("semelobj".utf8)
    /// The mark, the form's byte, and the length as eight bytes, little-endian.
    static let length = mark.count + 1 + MemoryLayout<UInt64>.size

    let form: StoredObjectForm
    let objectLength: Int

    init(form: StoredObjectForm, objectLength: Int) {
        self.form         = form
        self.objectLength = objectLength
    }

    /// The header at the start of `file`, or nil when it does not start with one.
    init?(startOf file: some DataProtocol) {
        let prefix = [UInt8](file.prefix(Self.length))
        guard prefix.count == Self.length, Array(prefix.prefix(Self.mark.count)) == Self.mark,
              let form = StoredObjectForm(rawValue: prefix[Self.mark.count]) else {
            return nil
        }
        var length: UInt64 = 0
        for (offset, byte) in prefix.suffix(MemoryLayout<UInt64>.size).enumerated() {
            length |= UInt64(byte) << (8 * offset)
        }
        guard length > 0, length <= UInt64(Int.max) else {
            return nil
        }
        self.init(form: form, objectLength: Int(length))
    }

    var bytes: [UInt8] {
        var bytes = Self.mark
        bytes.append(form.rawValue)
        withUnsafeBytes(of: UInt64(objectLength).littleEndian) { bytes.append(contentsOf: $0) }
        return bytes
    }
}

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

    private let files: DataObjectStore

    public init(storeRoot: URL) {
        files = DataObjectStore(storeRoot: storeRoot)
    }

    /// Every file in the store, with what it takes on disk and, from its header, the
    /// length of its object. Reads the first bytes of each file, not the whole.
    public func objects() -> [CacheObjectFile] {
        files.objects().map { file in
            let header = files.prefix(ofHash: file.hash, count: StoredObjectHeader.length)
                .flatMap { StoredObjectHeader(startOf: $0) }
            return CacheObjectFile(hash: file.hash, storedBytes: file.size, objectBytes: header?.objectLength)
        }
    }

    /// Writes `object` under `hash`, compressed when that makes it smaller, and says what
    /// its file takes on disk. Not checked against the hash: the caller has.
    public func store(hash: DataObjectHash, object: Data) throws -> Int {
        let file = Self.fileBytes(of: object)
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
        guard let header = StoredObjectHeader(startOf: file) else {
            throw CacheObjectReadError.notAnObjectFile(path: url.path)
        }
        let payload = file.dropFirst(StoredObjectHeader.length)
        let object: Data
        switch header.form {
        case .raw:
            object = Data(payload)
        case .lzfse:
            object = Self.decoded(payload, objectLength: header.objectLength)
        }
        guard object.count == header.objectLength else {
            throw CacheObjectReadError.lengthMismatch(path: url.path, objectLength: header.objectLength,
                                                      readLength: object.count)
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

    // MARK: - The file's bytes

    /// The header and the object compressed, or the header and the object as it is when
    /// compressing does not make it smaller. Compressed straight into the buffer the file
    /// is written from, which is the object's length less one: an encoding that does not
    /// fit is one that did not shrink it, and the encoder says so by writing nothing.
    static func fileBytes(of object: Data) -> [UInt8] {
        let headerLength = StoredObjectHeader.length
        let capacity     = max(0, object.count - 1)
        var file = [UInt8](repeating: 0, count: headerLength + capacity)
        let compressedLength = file.withUnsafeMutableBufferPointer { fileBuffer -> Int in
            object.withUnsafeBytes { objectBuffer -> Int in
                guard capacity > 0,
                      let destination = fileBuffer.baseAddress,
                      let source = objectBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(destination + headerLength, capacity, source, object.count,
                                                 nil, COMPRESSION_LZFSE)
            }
        }
        guard compressedLength > 0 else {
            var raw = StoredObjectHeader(form: .raw, objectLength: object.count).bytes
            raw.append(contentsOf: object)
            return raw
        }
        file.removeLast(capacity - compressedLength)
        file.replaceSubrange(0..<headerLength, with: StoredObjectHeader(form: .lzfse, objectLength: object.count).bytes)
        return file
    }

    /// The object LZFSE `payload` decodes to, at most `objectLength` bytes: fewer when the
    /// payload is cut short or is not LZFSE.
    static func decoded(_ payload: Data, objectLength: Int) -> Data {
        var object = Data(count: objectLength)
        let decodedLength = object.withUnsafeMutableBytes { objectBuffer -> Int in
            payload.withUnsafeBytes { payloadBuffer -> Int in
                guard let destination = objectBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let source = payloadBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(destination, objectLength, source, payloadBuffer.count,
                                                 nil, COMPRESSION_LZFSE)
            }
        }
        object.count = decodedLength
        return object
    }
}
