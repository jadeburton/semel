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
    private var shippedFolder: URL!
    private let searchFolders = ShippedBinary.searchFolders

    /// What the test-conditions library says first in a run it is in.
    private let active = "semel-test-conditions: active, clock moved 0 seconds, locale en_US\n"

    /// The binaries Semel ships, as files of a folder of this test's own: this package
    /// builds neither, and a test that runs them is the root package's
    /// (`TestBundleRunnerLocaleTests`).
    override func setUpWithError() throws {
        try super.setUpWithError()
        executor = RecordingToolRunner()
        ToolRunnerRegistry.instance.registerTool(descriptor: descriptor, toolExecutor: executor)
        shippedFolder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-shipped-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: shippedFolder, withIntermediateDirectories: true)
        for binary in ShippedBinary.allCases {
            try Data(binary.rawValue.utf8).write(to: shippedFolder.appendingPathComponent(binary.rawValue))
        }
        ShippedBinary.searchFolders = [shippedFolder]
    }

    override func tearDownWithError() throws {
        ShippedBinary.searchFolders = searchFolders
        try? FileManager.default.removeItem(at: shippedFolder)
        try super.tearDownWithError()
    }

    private func tree(_ files: [String: String]) throws -> NodeValue {
        let entries = try files.map { TreeManifestEntry(path: $0.key, hash: try $0.value.intern(), mode: FileMetadata.defaultMode) }
        return .value(try TreeManifest(entries: entries).toJSON().intern())
    }

    private func process(data: [String: NodeValue] = [:], classes: TestSelection? = nil) throws -> ProcessOutput {
        let configuration = """
            toolDescriptor.name=\(descriptor.name)
            toolDescriptor.version=\(descriptor.version)
            toolDescriptor.platform=\(descriptor.platform)
            toolDescriptor.architecture=\(descriptor.architecture)
            """
        let node = try TestBundleRunner(thisNode: NodeRecord(id: 1, kind: TestBundleRunner.kind))
        var inputs: [String: [String: NodeValue]] = [
            TestBundleRunner.configuration: ["configuration": .value(try configuration.intern())],
            TestBundleRunner.bundle: ["KitTests.xctest": try tree(["Contents/MacOS/KitTests": "binary", "Contents/Info.plist": "plist"])],
        ]
        if !data.isEmpty {
            inputs[TestBundleRunner.data] = data
        }
        // Every port the type declares is present, wired or not.
        inputs[TestBundleRunner.classes] = try classes.map { ["classes": .value(try $0.toJSON().intern())] } ?? [:]
        return try node.process(input: ProcessInput(inputValues: inputs))
    }

    /// The bundle is laid under its wire's key and named to xctest, the data beside it under
    /// theirs; the run is confined, in one time zone and one locale, Foundation's set by the
    /// library Semel ships.
    func test_runsTheBundleConfinedWithItsDataInAFixedTimeZoneAndLocale() throws {
        executor.errorOutput = active + "Test Suite 'All tests' passed.\n\t Executed 12 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n"

        _ = try process(data: ["testdata": try tree(["schema.json": "{}"])])

        XCTAssertEqual(executor.lastArguments, ["KitTests.xctest"])
        XCTAssertEqual(executor.lastInputFileNames.sorted(),
                       ["KitTests.xctest/Contents/Info.plist", "KitTests.xctest/Contents/MacOS/KitTests", "testdata/schema.json"])
        let environment = try XCTUnwrap(executor.invocations.last?.environment)
        XCTAssertEqual(environment[ToolSandbox.confinementKey], "true")
        XCTAssertEqual(environment["TZ"], "UTC")
        XCTAssertEqual(environment["LC_ALL"], "en_US.UTF-8")
        XCTAssertEqual(environment["SEMEL_LOCALE"], "en_US")
        XCTAssertEqual(environment["SWIFT_DETERMINISTIC_HASHING"], "1")
        XCTAssertEqual(environment["SEMEL_RANDOM_SEED"], "1")
        XCTAssertEqual(environment["SEMEL_CLOCK_START"], "1767225600")
        XCTAssertEqual(environment["DYLD_INSERT_LIBRARIES"],
                       shippedFolder.appendingPathComponent(ShippedBinary.testConditionsLibrary.rawValue).path)
    }

    /// A run the library did not get into ran in the machine user's locale: macOS drops the
    /// insertion silently for a hardened or protected program. It is not a pass.
    func test_aRunWithoutTheConditionsLibraryIsNotAPass() throws {
        executor.errorOutput = "\t Executed 12 tests, with 0 failures (0 unexpected) in 0.5 (0.6) seconds\n"

        XCTAssertThrowsError(try process()) { error in
            XCTAssertTrue("\(error)".contains("without Semel's test-conditions library"), "\(error)")
        }
    }

    /// Without the library beside Semel's executables there is no run at all.
    func test_withoutTheLibraryNothingRuns() throws {
        try FileManager.default.removeItem(at: shippedFolder.appendingPathComponent(ShippedBinary.testConditionsLibrary.rawValue))

        XCTAssertThrowsError(try process()) { error in
            XCTAssertTrue("\(error)".contains(ShippedBinary.testConditionsLibrary.rawValue), "\(error)")
        }
        XCTAssertTrue(executor.invocations.isEmpty)
    }

    /// The launcher and the library are part of the run, so their bytes are in the key: a
    /// Semel shipping others keys its runs apart.
    func test_theKeyHoldsTheLauncherAndTheLibrary() throws {
        let node = try TestBundleRunner(thisNode: NodeRecord(id: 1, kind: TestBundleRunner.kind))
        let input = ProcessInput(inputValues: [TestBundleRunner.configuration: ["configuration": .value(try "".intern())]])

        let material = try XCTUnwrap(try node.cacheKeyMaterial(input: input))
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("semel-shipped-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        try Data("another launcher".utf8).write(to: other.appendingPathComponent(ShippedBinary.confiningLauncher.rawValue))
        try Data(ShippedBinary.testConditionsLibrary.rawValue.utf8)
            .write(to: other.appendingPathComponent(ShippedBinary.testConditionsLibrary.rawValue))
        ShippedBinary.searchFolders = [other]
        let otherMaterial = try XCTUnwrap(try node.cacheKeyMaterial(input: input))

        XCTAssertTrue(material.contains("semel-confine="), material)
        XCTAssertTrue(material.contains("libSemelTestConditions.dylib="), material)
        XCTAssertFalse(material.contains("absent"), material)
        XCTAssertNotEqual(material, otherMaterial)
        let libraryLine = { (text: String) in text.split(separator: "\n").first { $0.hasPrefix("libSemelTestConditions") } }
        XCTAssertEqual(libraryLine(material), libraryLine(otherMaterial))
    }

    /// A run whose tests all passed publishes how many, and nothing that changes from run
    /// to run: the timings are in the log.
    func test_aPassingRunPublishesHowManyTestsPassed() throws {
        executor.errorOutput = active + """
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

    // MARK: - The classes a walk admits (B-172)

    private func resultLine(_ output: ProcessOutput) throws -> String {
        try XCTUnwrap(output.outputValues[TestBundleRunner.result]).expectValue().resolveAsString()
    }

    /// With classes wired, xctest is told to run those and no others, in one run, and the
    /// result says how many of the bundle's classes they were; the tests counted are theirs.
    func test_withClassesWiredXCTestRunsOnlyThoseInOneRun() throws {
        executor.errorOutput = active + "\t Executed 7 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n"

        let output = try process(classes: TestSelection(classes: ["KitTests.BTests", "KitTests.ATests"], classesSeen: 5))

        XCTAssertEqual(executor.invocations.count, 1)
        XCTAssertEqual(executor.lastArguments, ["-XCTest", "KitTests.ATests,KitTests.BTests", "KitTests.xctest"])
        XCTAssertEqual(try resultLine(output), "KitTests.xctest: 7 tests passed, in 2 of 5 classes.\n")
        XCTAssertEqual(executor.lastInputFileNames.sorted(),
                       ["KitTests.xctest/Contents/Info.plist", "KitTests.xctest/Contents/MacOS/KitTests"])
    }

    func test_oneClassIsOneOfManyAndTheEnvironmentIsTheSame() throws {
        executor.errorOutput = active + "\t Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n"

        let output = try process(classes: TestSelection(classes: ["KitTests.ATests"], classesSeen: 130))

        XCTAssertEqual(executor.lastArguments, ["-XCTest", "KitTests.ATests", "KitTests.xctest"])
        XCTAssertEqual(try resultLine(output), "KitTests.xctest: 1 tests passed, in 1 of 130 classes.\n")
        let environment = try XCTUnwrap(executor.invocations.last?.environment)
        XCTAssertEqual(environment["SWIFT_DETERMINISTIC_HASHING"], "1")
        XCTAssertEqual(environment[ToolSandbox.confinementKey], "true")
    }

    /// An empty selection must not reach xctest, which would run every class, the ones the
    /// walk did not admit among them: the line says none may run, and nothing runs.
    func test_withNoClassAdmittedNothingRunsAndTheLineSaysSo() throws {
        let output = try process(classes: TestSelection(classes: [], classesSeen: 4))

        XCTAssertTrue(executor.invocations.isEmpty)
        XCTAssertEqual(try resultLine(output), "KitTests.xctest: no test class may run as a node (0 of 4 classes).\n")
        XCTAssertEqual(try XCTUnwrap(output.outputValues[TestBundleRunner.infoLog]).expectValue().resolveAsString(), "")
    }

    /// Unwired, the whole bundle runs as it did, and the line has no classes in it.
    func test_withoutClassesWiredTheWholeBundleRuns() throws {
        executor.errorOutput = active + "\t Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n"

        let output = try process()

        XCTAssertEqual(executor.lastArguments, ["KitTests.xctest"])
        XCTAssertEqual(try resultLine(output), "KitTests.xctest: 3 tests passed.\n")
    }

    func test_theNodeDeclaresTheClassesPortAndItsVersion() {
        XCTAssertEqual(TestBundleRunner.implementationVersion, 5)
        XCTAssertEqual(TestBundleRunner.classes, "classes")
        XCTAssertTrue(TestBundleRunner.descriptor.inputPorts.contains { $0.name == "classes" })
    }

    /// A failed test is the bundle's error, with what xctest said.
    func test_aFailedTestIsTheBundlesError() throws {
        executor.exitCode = 1
        executor.errorOutput = active + """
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
