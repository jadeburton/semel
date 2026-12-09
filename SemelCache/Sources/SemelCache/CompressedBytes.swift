// CompressedBytes.swift
// SemelCache
//
// Bytes a cache keeps on disk, compressed with LZFSE where that makes them smaller. Two
// stores use it: the index's rows, for an entry's content (`SQLiteCacheStore`), and a cache
// server's object files (`CacheObjectStore`). Here, in the library both link, so the header
// and the codec are written once.
//
// What is compressed is only how the bytes are kept. A caller hands the store the bytes and
// gets the same bytes back; a key, a hash, a wire message and a length a client is told are
// all of the bytes as they are.

import Compression
import Foundation

/// How the bytes after a header are held.
public enum CompressedForm: UInt8, Sendable {
    /// As they are: bytes LZFSE could not make smaller, such as an object already
    /// compressed or an entry of a few hundred bytes.
    case raw   = 0
    /// LZFSE, Apple's own codec: three to four times smaller on executables and compiler
    /// outputs and several times smaller on an entry's JSON, and decoded at about 500 MB/s,
    /// so a 100 MB executable comes back in a fifth of a second. LZMA is smaller still, a
    /// sixth, but takes 50 s to encode one and over half a second to decode it; zlib and
    /// Brotli are no smaller and decode slower.
    case lzfse = 1
}

/// The first bytes of what a `CompressedBytes` writes: its mark, the form the bytes follow
/// in, and their own length.
public struct CompressedHeader: Equatable, Sendable {
    public let form: CompressedForm
    /// The length of the bytes as they were handed in, which the decoder is held to.
    public let length: Int

    public init(form: CompressedForm, length: Int) {
        self.form   = form
        self.length = length
    }
}

/// Stored bytes that do not give back what was stored. Never wrong bytes of the right
/// length on account of the header: whatever the damage, the read fails.
public enum CompressedBytesError: Error, Equatable, CustomStringConvertible {
    /// The bytes do not start with this format's header: written by something else, or
    /// before the store compressed.
    case noHeader
    /// The payload gave back more or fewer bytes than the header says: cut short, or not in
    /// the form the header names.
    case lengthMismatch(expected: Int, decoded: Int)

    public var description: String {
        switch self {
        case .noHeader:
            return "the stored bytes do not start with the header this store writes"
        case .lengthMismatch(let expected, let decoded):
            return "the stored bytes gave back \(decoded) bytes where the header says \(expected)"
        }
    }
}

/// A format for bytes on disk: a header — a mark, the form's byte and the length as eight
/// bytes, little-endian — then the bytes as they are or LZFSE-compressed, whichever is
/// smaller. A reader never guesses: bytes without the mark are not this format's, and the
/// length is what the decoder is held to.
///
/// Each use has a mark of its own, of eight bytes so that the hex of a header lines up
/// whichever use wrote it. An object file put in the index, or an entry's content copied
/// into the object folder, is then refused as not this store's, rather than read as the
/// other's, and a person reading a hex dump can tell the two apart from the first word.
public struct CompressedBytes: Sendable {

    /// An entry's content in the cache's index (`SQLiteCacheStore`).
    public static let entryContent = CompressedBytes(mark: "semelent")

    public let mark: [UInt8]

    public init(mark: String) {
        self.mark = Array(mark.utf8)
    }

    /// The mark, the form's byte and the length.
    public var headerLength: Int {
        mark.count + 1 + MemoryLayout<UInt64>.size
    }

    /// The header at the start of `bytes`, or nil when they do not start with this format's.
    /// Reads no further than the header, so a listing can size a file from its first bytes.
    public func header(atStartOf bytes: some DataProtocol) -> CompressedHeader? {
        let prefix = [UInt8](bytes.prefix(headerLength))
        guard prefix.count == headerLength, Array(prefix.prefix(mark.count)) == mark,
              let form = CompressedForm(rawValue: prefix[mark.count]) else {
            return nil
        }
        var length: UInt64 = 0
        for (offset, byte) in prefix.suffix(MemoryLayout<UInt64>.size).enumerated() {
            let shift = 8 * offset
            length |= UInt64(byte) << shift
        }
        guard length <= UInt64(Int.max) else {
            return nil
        }
        return CompressedHeader(form: form, length: Int(length))
    }

    /// The header and `bytes` compressed, or the header and `bytes` as they are when
    /// compressing does not make them smaller. Compressed straight into the buffer that is
    /// returned, which has room for the bytes' length less one: an encoding that does not
    /// fit is one that did not shrink them, and the encoder says so by writing nothing.
    public func packed(_ bytes: Data) -> Data {
        let headerLength = self.headerLength
        let capacity     = max(0, bytes.count - 1)
        var packed = Data(count: headerLength + capacity)
        let compressedLength = packed.withUnsafeMutableBytes { packedBuffer -> Int in
            bytes.withUnsafeBytes { sourceBuffer -> Int in
                guard capacity > 0,
                      let destination = packedBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let source = sourceBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(destination + headerLength, capacity, source, bytes.count,
                                                 nil, COMPRESSION_LZFSE)
            }
        }
        guard compressedLength > 0 else {
            var raw = headerBytes(CompressedHeader(form: .raw, length: bytes.count))
            raw.append(bytes)
            return raw
        }
        packed.count = headerLength + compressedLength
        packed.replaceSubrange(0..<headerLength, with: headerBytes(CompressedHeader(form: .lzfse, length: bytes.count)))
        return packed
    }

    /// The bytes `packed` was made from. Throws when it does not start with this format's
    /// header, or its payload does not give back the length the header says.
    ///
    /// LZFSE carries no checksum, so a flipped bit can decode to the right length and the
    /// wrong bytes; a caller whose bytes are named by their hash checks it.
    public func unpacked(_ packed: Data) throws -> Data {
        guard let header = header(atStartOf: packed) else {
            throw CompressedBytesError.noHeader
        }
        let payload = packed.dropFirst(headerLength)
        let bytes: Data
        switch header.form {
        case .raw:
            bytes = Data(payload)
        case .lzfse:
            bytes = Self.decoded(payload, length: header.length)
        }
        guard bytes.count == header.length else {
            throw CompressedBytesError.lengthMismatch(expected: header.length, decoded: bytes.count)
        }
        return bytes
    }

    // MARK: - The header and the codec

    private func headerBytes(_ header: CompressedHeader) -> Data {
        var bytes = Data(mark)
        bytes.append(header.form.rawValue)
        withUnsafeBytes(of: UInt64(header.length).littleEndian) { bytes.append(contentsOf: $0) }
        return bytes
    }

    /// What LZFSE `payload` decodes to, at most `length` bytes: fewer when the payload is
    /// cut short or is not LZFSE.
    private static func decoded(_ payload: Data, length: Int) -> Data {
        guard length > 0 else {
            return Data()
        }
        var bytes = Data(count: length)
        let decodedLength = bytes.withUnsafeMutableBytes { bytesBuffer -> Int in
            payload.withUnsafeBytes { payloadBuffer -> Int in
                guard let destination = bytesBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let source = payloadBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(destination, length, source, payloadBuffer.count,
                                                 nil, COMPRESSION_LZFSE)
            }
        }
        bytes.count = decodedLength
        return bytes
    }
}
