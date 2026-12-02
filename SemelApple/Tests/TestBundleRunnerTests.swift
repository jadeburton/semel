//
//  TestBundleRunnerTests.swift
//  SemelAppleTests
//

@testable import SemelApple
import SemelDatabaseModels
import SemelNodeKit
import XCTest

final class TestBundleRunnerTests: SemelAppleTestCase {

    private let descriptor = ToolDescriptor(name: "xctest", version: "Xcode 27.2 (27B52)", platform: "macOS",
                                            architecture: "arm64", recursiveHash: nil)
    private var executor: RecordingToolRunner!

    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
    }

    private func tree(_ files: [String: String]) throws -> NodeValue {
        let entries = try files.map { TreeManifestEntry(path: $0.key, hash: try $0.value.intern(), mode: FileMetadata.defaultMode) }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    private func process(data: [String: NodeValue] = [:], properties: [String: String] = [:]) throws -> ProcessOutput {
        let configuration = """
            toolDescriptor.name=\(descriptor.name)
            toolDescriptor.version=\(descriptor.version)
            toolDescriptor.platform=\(descriptor.platform)
            toolDescriptor.architecture=\(descriptor.architecture)
            """
        let node = try TestBundleRunner(thisNode: NodeRecord(id: 1, kind: TestBundleRunner.kind, properties: properties))
        var inputs: [String: [String: NodeValue]] = [
            TestBundleRunner.configuration: ["configuration": .value(try configuration.intern())],
            TestBundleRunner.bundle: ["KitTests.xctest": try tree(["Contents/MacOS/KitTests": "binary", "Contents/Info.plist": "plist"])],
        ]
        if !data.isEmpty {
            inputs[TestBundleRunner.data] = data
        }
        return try node.process(input: ProcessInput(inputValues: inputs))
    }

    /// The bundle is laid under its wire's key and named to xctest, the data beside it under
    /// theirs; the run is confined, in one time zone and one locale.
    func test_runsTheBundleConfinedWithItsDataInAFixedTimeZoneAndLocale() throws {
        executor.errorOutput = "Test Suite 'All tests' passed.\n\t Executed 12 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n"

        _ = try process(data: ["testdata": try tree(["schema.json": "{}"])])

        XCTAssertEqual(executor.lastArguments, ["KitTests.xctest"])
        XCTAssertEqual(executor.lastInputFileNames.sorted(),
                       ["KitTests.xctest/Contents/Info.plist", "KitTests.xctest/Contents/MacOS/KitTests", "testdata/schema.json"])
        let environment = try XCTUnwrap(executor.invocations.last?.environment)
        XCTAssertEqual(environment[ToolSandbox.confinementKey], "true")
        XCTAssertEqual(environment["TZ"], "UTC")
        XCTAssertEqual(environment["LC_ALL"], "en_US.UTF-8")
    }

    /// A run whose tests all passed publishes how many, and nothing that changes from run
    /// to run: the timings are in the log.
    func test_aPassingRunPublishesHowManyTestsPassed() throws {
        executor.errorOutput = """
            Test Suite 'KitTests.xctest' passed.
            \t Executed 1375 tests, with 0 failures (0 unexpected) in 23.0 (23.1) seconds
            Test Suite 'All tests' passed.
            \t Executed 1375 tests, with 0 failures (0 unexpected) in 23.0 (23.2) seconds
            """

        let output = try process()

        XCTAssertEqual(try XCTUnwrap(output.outputValues[TestBundleRunner.result]).expectValue().resolveAsString(),
                       "KitTests.xctest: 1375 tests passed.\n")
        XCTAssertTrue(try XCTUnwrap(output.outputValues[TestBundleRunner.infoLog]).expectValue().resolveAsString().contains("23.2"))
    }

    /// A run of one class names it to xctest, as XCTest names it, and publishes its line under
    /// the bundle and the class: the target's result joins one such line per class.
    func test_aRunOfOneClassRunsThatClassAndNamesItOnTheResult() throws {
        executor.errorOutput = """
            Test Suite 'Selected tests' passed.
            \t Executed 12 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds
            """

        let output = try process(properties: [TestBundleRunner.testClassProperty: "KitTests.AppLockTests"])

        XCTAssertEqual(executor.lastArguments, ["-XCTest", "KitTests.AppLockTests", "KitTests.xctest"])
        XCTAssertEqual(try XCTUnwrap(output.outputValues[TestBundleRunner.result]).expectValue().resolveAsString(),
                       "KitTests.xctest AppLockTests: 12 tests passed.\n")
    }

    /// A failed class is that class's error, so a report names the class that failed.
    func test_aFailedClassIsThatClassesError() throws {
        let node = try TestBundleRunner(thisNode: NodeRecord(id: 1, kind: TestBundleRunner.kind,
                                                             properties: [TestBundleRunner.testClassProperty: "KitTests.AppLockTests"]))

        let subject = node.errorSubject(input: ProcessInput(inputValues: [TestBundleRunner.bundle: ["KitTests.xctest": .value(try "".intern())]]))

        XCTAssertEqual(subject, .target(name: "KitTests.xctest AppLockTests"))
    }

    /// A failed test is the bundle's error, with what xctest said.
    func test_aFailedTestIsTheBundlesError() throws {
        executor.exitCode = 1
        executor.errorOutput = """
            KitTests.swift:12: error: -[KitTests.KitTests testSum] : XCTAssertEqual failed: ("3") is not equal to ("4")
            \t Executed 2 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds
            """

        let output = try process()

        guard case .noValue(.error(let messageHash)) = try XCTUnwrap(output.outputValues[TestBundleRunner.result]) else {
            return XCTFail("the result must carry the error")
        }
        XCTAssertTrue(try messageHash.resolveAsString().contains("testSum"))
    }

    /// A run that exits cleanly with failures counted, or with no summary at all, is not a pass.
    func test_onlyASummaryWithNoFailuresIsAPass() {
        XCTAssertEqual(TestBundleRunner.testsPassed(in: "\t Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds"), 3)
        XCTAssertEqual(TestBundleRunner.testsPassed(in: "\t Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds"), 1)
        XCTAssertNil(TestBundleRunner.testsPassed(in: "\t Executed 3 tests, with 1 failure (0 unexpected) in 0.1 (0.1) seconds"))
        XCTAssertNil(TestBundleRunner.testsPassed(in: "nothing ran"))
    }
}
