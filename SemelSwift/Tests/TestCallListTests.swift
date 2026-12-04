//
//  TestCallListTests.swift
//  SemelSwiftTests
//
//  The project's list of what its tests may call (B-172): how a line matches a symbol, and
//  which line wins when several do. A `usr:` pattern may end in `*`, which is how one line
//  takes an Objective-C class's members.
//

import CryptoKit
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

    // MARK: - The shipped list and the project's over it

    /// The same pattern in both lists takes the project's class; otherwise the most specific
    /// line of either wins, the shipped one too.
    func test_theProjectsLineReplacesTheShippedOneOnlyForTheSamePattern() throws {
        let shipped = "pure usr:c:objc(cs)NSFileManager*\nclock Foundation.NSFileManager.fileExists(atPath:)\n"

        XCTAssertEqual(try TestCallList(shipped: shipped, project: nil).classify(fileExists), .clock)
        XCTAssertEqual(try TestCallList(shipped: shipped, project: "ambient Foundation.NSFileManager.fileExists(atPath:)")
                        .classify(fileExists), .ambient, "the same pattern: the project's")
        XCTAssertEqual(try TestCallList(shipped: shipped, project: "ambient Foundation.NSFileManager*").classify(fileExists), .clock,
                       "the shipped line is more specific")
        XCTAssertEqual(try TestCallList(shipped: shipped, project: "ambient usr:c:objc(cs)NSFileManager(im)*").classify(fileExists),
                       .clock, "an exact name beats any USR prefix, whichever list it is in")
    }

    /// An error says which list it is in.
    func test_anErrorNamesItsList() {
        XCTAssertThrowsError(try TestCallList(shipped: "pure Swift.*\n", project: "pure Swift.*\nsometimes Swift.Array\n")) { error in
            XCTAssertEqual("\(error)", "the project's test list, line 2: `sometimes` is not a class (pure, sandboxed, clock, ambient)")
        }
        XCTAssertThrowsError(try TestCallList(shipped: "sometimes Swift.Array\n", project: nil)) { error in
            XCTAssertTrue("\(error)".hasPrefix("the shipped test list, line 1:"), "\(error)")
        }
    }

    /// The shipped list is part of the walk's version: a change to its text without a new
    /// `TestCallWalker.implementationVersion` would leave every walk cached under the old
    /// list. Change both, and the digest here.
    func test_theShippedListsTextIsPinnedToTheWalkersVersion() throws {
        let digest = SHA256.hash(data: Data(TestCallList.shipped.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual("\(TestCallWalker.implementationVersion) \(digest)",
                       "4 e2534c9f38755a708292de1ecd9ffc282b1f19ef5817a734106b0131156b9672")
        XCTAssertNoThrow(try TestCallList(shipped: TestCallList.shipped, project: nil))
    }

    /// What the shipped list says of the leaves the conditions cannot hold, and of those
    /// they do.
    func test_theShippedListNamesTheLeavesNotHeld() throws {
        let list = try TestCallList(shipped: TestCallList.shipped, project: nil)
        func symbol(_ usr: String, _ module: String?, _ name: String) -> SwiftCallGraph.Symbol {
            .init(usr: usr, module: module, qualifiedName: name)
        }
        let cases: [(SwiftCallGraph.Symbol, TestCallClass?)] = [
            (symbol("s:10Foundation4DateVACycfc", "Foundation", "Date.init()"), .clock),
            (symbol("s:12_Concurrency15ContinuousClockV3nowAC7InstantVvgZ", "_Concurrency", "ContinuousClock.now.getter"), .clock),
            (symbol("c:@F@SecTrustEvaluateWithError", nil, "SecTrustEvaluateWithError(_:_:)"), .clock),
            (symbol("c:@F@mach_absolute_time", nil, "mach_absolute_time()"), .clock),
            (symbol("c:objc(cs)NSProcessInfo(im)hostName", nil, "NSProcessInfo.hostName.getter"), .ambient),
            (symbol("c:objc(cs)NSProcessInfo(im)environment", nil, "NSProcessInfo.environment.getter"), .pure),
            (symbol("c:objc(cs)NSProcessInfo(cm)processInfo", nil, "NSProcessInfo.processInfo.getter"), .pure),
            (symbol("c:objc(cs)NSProcessInfo(py)processIdentifier", nil, "NSProcessInfo.processIdentifier"), .ambient),
            (symbol("c:objc(cs)NSTask(im)launchAndReturnError:", nil, "NSTask.run()"), .ambient),
            (symbol("s:SO9hashValueSivg", "Swift", "ObjectIdentifier.hashValue.getter"), .ambient),
            // Left to the SDK's default, which the walk applies: no line.
            (symbol("c:@F@arc4random_uniform", nil, "arc4random_uniform(_:)"), nil),
            (symbol("c:objc(cs)NSUserDefaults(im)boolForKey:", nil, "NSUserDefaults.bool(forKey:)"), nil),
            (symbol("s:10Foundation4UUIDVACycfc", "Foundation", "UUID.init()"), nil),
            (symbol("s:Si6random2inS2nSnySiG_tFZ", "Swift", "FixedWidthInteger.random(in:)"), nil),
        ]
        for (symbol, expected) in cases {
            XCTAssertEqual(list.classify(symbol), expected, TestCallList.name(of: symbol))
        }
    }
}
