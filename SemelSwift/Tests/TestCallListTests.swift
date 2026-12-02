//
//  TestCallListTests.swift
//  SemelSwiftTests
//
//  The project's list of what its tests may call (B-172): how a line matches a symbol, and
//  which line wins when several do. A `usr:` pattern may end in `*`, which is how one line
//  takes an Objective-C class's members.
//

@testable import SemelSwift
import XCTest

final class TestCallListTests: XCTestCase {

    private let fileExists = SwiftCallGraph.Symbol(usr: "c:objc(cs)NSFileManager(im)fileExistsAtPath:", module: "Foundation",
                                                    qualifiedName: "NSFileManager.fileExists(atPath:)")

    private func callClass(of symbol: SwiftCallGraph.Symbol, list: String) throws -> TestCallClass? {
        try TestCallList(text: list).classify(symbol)
    }

    func test_aUSRPrefixTakesEverySymbolWhoseUSRStartsWithIt() throws {
        let list = "ambient usr:c:objc(cs)NSFileManager*"

        XCTAssertEqual(try callClass(of: fileExists, list: list), .ambient)
        let other = SwiftCallGraph.Symbol(usr: "c:objc(cs)NSFileManager(cm)defaultManager", module: nil, qualifiedName: "NSFileManager.defaultManager")
        XCTAssertEqual(try callClass(of: other, list: list), .ambient)
        let unrelated = SwiftCallGraph.Symbol(usr: "c:objc(cs)NSData(im)length", module: "Foundation", qualifiedName: "NSData.length")
        XCTAssertNil(try callClass(of: unrelated, list: list))
    }

    /// Exact USR, then exact name, then the longest USR prefix, then the longest name
    /// prefix, whatever order the lines come in.
    func test_theMostSpecificLineWinsAcrossAllFourKinds() throws {
        let usr = "usr:\(fileExists.usr)"
        let name = "Foundation.NSFileManager.fileExists(atPath:)"
        let usrPrefix = "usr:c:objc(cs)NSFileManager*"
        let longUSRPrefix = "usr:c:objc(cs)NSFileManager(im)*"
        let namePrefix = "Foundation.NSFileManager*"
        let longNamePrefix = "Foundation.NSFileManager.file*"

        XCTAssertEqual(try callClass(of: fileExists, list: "clock \(name)\npure \(usr)\nambient \(longUSRPrefix)\nambient \(namePrefix)\n"), .pure)
        XCTAssertEqual(try callClass(of: fileExists, list: "ambient \(longUSRPrefix)\nclock \(name)\nambient \(namePrefix)\n"), .clock)
        XCTAssertEqual(try callClass(of: fileExists, list: "ambient \(namePrefix)\nclock \(longNamePrefix)\npure \(usrPrefix)\n"), .pure,
                       "a USR prefix beats any name prefix")
        XCTAssertEqual(try callClass(of: fileExists, list: "ambient \(usrPrefix)\nclock \(longUSRPrefix)\nambient \(namePrefix)\n"), .clock,
                       "the longer USR prefix wins")
        XCTAssertEqual(try callClass(of: fileExists, list: "clock \(usrPrefix)\nambient \(longUSRPrefix)\n"), .ambient,
                       "the longer USR prefix wins whichever line comes first")
        XCTAssertEqual(try callClass(of: fileExists, list: "ambient \(namePrefix)\nclock \(longNamePrefix)\n"), .clock,
                       "the longer name prefix wins")
    }

    /// A list that is wrong is wrong about a line it names, and about nothing else.
    func test_aStarAloneAfterUsrIsAnErrorOnItsLine() {
        XCTAssertThrowsError(try TestCallList(text: "pure Swift.*\nambient usr:*\n")) { error in
            XCTAssertEqual((error as? TestCallListError)?.line, 2)
            XCTAssertTrue("\(error)".contains("names no USR"), "\(error)")
        }
    }

    func test_aStarAnywhereButTheEndIsAnErrorOnItsLine() {
        for pattern in ["usr:c:objc(cs)*Manager", "usr:c:*objc*", "usr:c:objc(cs)*Manager*", "usr:c:objc(cs)NSFile*Manager",
                        "Foundation.*.Date", "Foundation.*Date*"] {
            XCTAssertThrowsError(try TestCallList(text: "\n# first\nambient \(pattern)\n"), pattern) { error in
                XCTAssertEqual((error as? TestCallListError)?.line, 3, pattern)
                XCTAssertTrue("\(error)".contains("`*` may only end a pattern"), "\(pattern): \(error)")
            }
        }
    }

    /// A USR with no star is still an exact USR: the prefix is not taken for it.
    func test_aUSRWithNoStarMatchesOnlyItself() throws {
        let list = "ambient usr:c:objc(cs)NSFileManager"

        XCTAssertNil(try callClass(of: fileExists, list: list))
        let exact = SwiftCallGraph.Symbol(usr: "c:objc(cs)NSFileManager", module: nil, qualifiedName: "NSFileManager")
        XCTAssertEqual(try callClass(of: exact, list: list), .ambient)
    }

    func test_aPrefixLineAndAnExactLineOfTheSameTextAreDistinctPatterns() throws {
        let list = "pure usr:c:objc(cs)NSFileManager\nambient usr:c:objc(cs)NSFileManager*\n"
        let exact = SwiftCallGraph.Symbol(usr: "c:objc(cs)NSFileManager", module: nil, qualifiedName: "NSFileManager")

        XCTAssertEqual(try callClass(of: exact, list: list), .pure)
        XCTAssertEqual(try callClass(of: fileExists, list: list), .ambient)
    }
}
