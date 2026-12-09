// CompressedBytesTests.swift
// SemelCacheTests
//
// The format an entry's content and a cache server's objects are kept in, on its own: what
// it gives back, and what it refuses rather than give back wrong.

import Foundation
import SemelCache
import XCTest

final class CompressedBytesTests: XCTestCase {

    private let format = CompressedBytes(mark: "testmark")

    func test_bytesComeBackAsTheyWentInWhateverTheirForm() throws {
        let text  = Data(String(repeating: "a spec row, and another like it; ", count: 1_000).utf8)
        let short = Data("{}".utf8)
        for bytes in [text, short, Data()] {
            let packed = format.packed(bytes)
            XCTAssertEqual(try format.unpacked(packed), bytes)
            XCTAssertEqual(format.header(atStartOf: packed)?.length, bytes.count)
        }
        XCTAssertEqual(format.header(atStartOf: format.packed(text))?.form, .lzfse)
        XCTAssertEqual(format.header(atStartOf: format.packed(short))?.form, .raw, "two bytes do not shrink")
    }

    /// Each use has its own mark, so bytes one wrote are not read as the other's.
    func test_bytesUnderAnotherMarkAreRefused() throws {
        let packed = CompressedBytes(mark: "othermrk").packed(Data("payload".utf8))
        XCTAssertNil(format.header(atStartOf: packed))
        XCTAssertThrowsError(try format.unpacked(packed)) { error in
            XCTAssertEqual(error as? CompressedBytesError, .noHeader)
        }
        XCTAssertThrowsError(try format.unpacked(Data("{\"plain\":\"json\"}".utf8))) { error in
            XCTAssertEqual(error as? CompressedBytesError, .noHeader)
        }
    }

    func test_aPayloadCutShortIsRefused() throws {
        let text   = Data(String(repeating: "abcdefgh", count: 10_000).utf8)
        var packed = format.packed(text)
        packed.removeLast(packed.count / 3)
        XCTAssertThrowsError(try format.unpacked(packed)) { error in
            guard case .lengthMismatch(let expected, let decoded) = error as? CompressedBytesError else {
                return XCTFail("got \(error)")
            }
            XCTAssertEqual(expected, text.count)
            XCTAssertLessThan(decoded, text.count)
        }
    }
}
