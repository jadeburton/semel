//
//  TestSelectionTests.swift
//  SemelNodeKitTests
//
//  The test classes a run may take as a node (B-172): sorted and unique, and carried between
//  toolchains as a typed value.
//

@testable import SemelNodeKit
import XCTest

final class TestSelectionTests: XCTestCase {

    /// However the classes arrive, they are kept sorted and once each, so the same walk
    /// publishes the same bytes; the count of classes seen is not touched.
    func test_classesAreSortedAndUnique() {
        let selection = TestSelection(classes: ["KitTests.ZTests", "KitTests.ATests", "KitTests.ZTests", "KitTests.MTests"],
                                      classesSeen: 9)

        XCTAssertEqual(selection.classes, ["KitTests.ATests", "KitTests.MTests", "KitTests.ZTests"])
        XCTAssertEqual(selection.classesSeen, 9)
        XCTAssertEqual(TestSelection(classes: ["b", "a"], classesSeen: 2), TestSelection(classes: ["a", "b", "a"], classesSeen: 2))
    }

    func test_aSelectionRoundTripsThroughTheRegistryUnderItsKind() throws {
        XCTAssertEqual(TestSelection.kind, 57)
        try TypeRegistry.register(types: [TestSelection.self])
        let selection = TestSelection(classes: ["KitTests.BTests", "KitTests.ATests"], classesSeen: 4)

        let decoded: TestSelection = try TypeRegistry.decodeAndCast(encodedJSON: try selection.toJSON())

        XCTAssertEqual(decoded, selection)
    }

    func test_aSelectionOfNoClassesIsEmptyAndRemembersHowManyWereSeen() {
        let selection = TestSelection(classes: [], classesSeen: 3)

        XCTAssertTrue(selection.classes.isEmpty)
        XCTAssertEqual(selection.classesSeen, 3)
    }
}
