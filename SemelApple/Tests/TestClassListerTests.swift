//
//  TestClassListerTests.swift
//  SemelAppleTests
//

@testable import SemelApple
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class TestClassListerTests: SemelAppleTestCase {

    private let descriptor = ToolDescriptor(name: "swiftpm-xctest-helper", version: "Xcode 27.2 (27B52)", platform: "macOS",
                                            architecture: "arm64", recursiveHash: nil)
    private var executor: RecordingToolRunner!

    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
    }

    /// What the helper writes: XCTest's suites, a bundle's, then one per class, its tests
    /// below — here out of order, with an empty class and a class named twice.
    private let listing = """
        {"name": "All Tests", "tests": [
          {"name": "KitTests.xctest", "tests": [
            {"name": "KitTests.ZoneTests", "tests": [{"name": "testA"}]},
            {"name": "KitTests.AppLockTests", "tests": [{"name": "testLock"}, {"name": "testUnlock"}]},
            {"name": "KitTests.NoTests", "tests": []},
            {"name": "KitTests.AppLockTests", "tests": [{"name": "testLock"}]}
          ]}
        ]}
        """

    private func process(properties: [String: String] = ["runner": "testRunKitTests", "result": "KitTests.result"]) throws -> ProcessOutput {
        let configuration = """
            toolDescriptor.name=\(descriptor.name)
            toolDescriptor.version=\(descriptor.version)
            toolDescriptor.platform=\(descriptor.platform)
            toolDescriptor.architecture=\(descriptor.architecture)
            """
        let bundle = TreeManifest(entries: [TreeManifestEntry(path: "Contents/MacOS/KitTests", hash: try "binary".intern(), mode: 0o755)])
        let node = try TestClassLister(thisNode: NodeRecord(id: 1, kind: TestClassLister.kind, properties: properties))
        return try node.process(input: ProcessInput(inputValues: [
            TestClassLister.configuration: ["configuration": .value(try configuration.intern())],
            TestClassLister.bundle: ["KitTests.xctest": .value(try bundle.toJSON().intern())],
        ]))
    }

    /// The helper is given the bundle laid under its name and the file to write, and runs
    /// confined, in the runs' time zone and locale: loading the bundle runs its code.
    func test_listsTheBundleConfinedWithTheHelper() throws {
        executor.producedFiles = [TestClassLister.listingFile: Array(listing.utf8)]

        _ = try process()

        XCTAssertEqual(executor.lastArguments, ["KitTests.xctest", "tests.json"])
        XCTAssertEqual(executor.lastInputFileNames, ["KitTests.xctest/Contents/MacOS/KitTests"])
        let environment = try XCTUnwrap(executor.invocations.last?.environment)
        XCTAssertEqual(environment[ToolSandbox.confinementKey], "true")
        XCTAssertEqual(environment["TZ"], "UTC")
    }

    /// One run per class with a test, sorted and once each, through the func the
    /// converter named, joined into the product it named.
    func test_writesOneRunPerClassJoinedIntoTheProduct() throws {
        executor.producedFiles = [TestClassLister.listingFile: Array(listing.utf8)]

        let formula = try XCTUnwrap(try process().outputValues[TestClassLister.formula]).expectValue().resolveAsString()

        XCTAssertTrue(formula.hasSuffix("""
            product 'KitTests.result' =
                TestResultJoiner(bundle: 'KitTests.xctest', input: [
                    'KitTests.AppLockTests': testRunKitTests(testClass: 'KitTests.AppLockTests'),
                    'KitTests.ZoneTests': testRunKitTests(testClass: 'KitTests.ZoneTests')
                ]).result

            """), "got:\n\(formula)")
    }

    /// A bundle with no test class still has its product: the joiner says so.
    func test_aBundleWithNoTestClassStillHasItsProduct() throws {
        executor.producedFiles = [TestClassLister.listingFile: Array(#"{"name": "All Tests", "tests": [{"name": "KitTests.xctest", "tests": []}]}"#.utf8)]

        let formula = try XCTUnwrap(try process().outputValues[TestClassLister.formula]).expectValue().resolveAsString()

        XCTAssertTrue(formula.hasSuffix("product 'KitTests.result' = TestResultJoiner(bundle: 'KitTests.xctest').result\n"), "got:\n\(formula)")
    }

    /// A failed listing is the bundle's error, with what the helper said.
    func test_aFailedListingIsTheBundlesError() throws {
        executor.exitCode = 1
        executor.errorOutput = "dlopen failed: image not found"

        guard case .noValue(.error(let messageHash)) = try XCTUnwrap(try process().outputValues[TestClassLister.formula]) else {
            return XCTFail("the formula must carry the error")
        }
        XCTAssertTrue(try messageHash.resolveAsString().contains("image not found"))
    }

    /// Text that is not the helper's tree, and a name the formula cannot hold, are errors
    /// naming what was read.
    func test_whatCannotBeWrittenIsRefused() {
        XCTAssertThrowsError(try TestClassLister.testClasses(inListing: Data("not json".utf8))) { error in
            XCTAssertEqual(error as? TestClassListerError, .unreadableListing("not json"))
        }
        XCTAssertThrowsError(try TestClassLister.formula(classes: ["Kit.It's"], runner: "run", product: "Kit.result", bundle: "Kit.xctest")) { error in
            XCTAssertEqual(error as? TestClassListerError, .unexpectedName("Kit.It's"))
        }
        XCTAssertThrowsError(try TestClassLister.formula(classes: [], runner: "run(x)", product: "Kit.result", bundle: "Kit.xctest"))
    }
}

final class TestResultJoinerTests: SemelAppleTestCase {

    /// The classes' lines, in the order of the classes' names, whatever order they came in.
    func test_joinsTheClassesLinesInOrder() throws {
        let node = try TestResultJoiner(thisNode: NodeRecord(id: 1, kind: TestResultJoiner.kind, properties: ["bundle": "Kit.xctest"]))

        let output = try node.process(input: ProcessInput(inputValues: [TestResultJoiner.input: [
            "Kit.ZoneTests":    .value(try "Kit.xctest ZoneTests: 1 tests passed.\n".intern()),
            "Kit.AppLockTests": .value(try "Kit.xctest AppLockTests: 2 tests passed.\n".intern()),
        ]]))

        XCTAssertEqual(try XCTUnwrap(output.outputValues[TestResultJoiner.result]).expectValue().resolveAsString(),
                       "Kit.xctest AppLockTests: 2 tests passed.\nKit.xctest ZoneTests: 1 tests passed.\n")
    }

    func test_noClassesSaySo() throws {
        let node = try TestResultJoiner(thisNode: NodeRecord(id: 1, kind: TestResultJoiner.kind, properties: ["bundle": "Kit.xctest"]))

        let output = try node.process(input: ProcessInput(inputValues: [TestResultJoiner.input: [:]]))

        XCTAssertEqual(try XCTUnwrap(output.outputValues[TestResultJoiner.result]).expectValue().resolveAsString(),
                       "Kit.xctest: no test classes.\n")
    }
}
