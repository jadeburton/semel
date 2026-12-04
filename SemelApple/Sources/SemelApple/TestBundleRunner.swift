//
//  TestBundleRunner.swift
//  SemelApple
//
//  Runs a test bundle with `xctest` and publishes that its tests passed, as a value: the
//  graph's own test, which runs again only when the bundle, the data it reads or the
//  machine facts in its key change, and whose result is cached and shared like a compile's
//  (B-172). A test whose result is not a function of those does not belong here; it runs
//  outside the graph, in a client (FUTURE 11). What this node does to keep it a function:
//  the tool runs confined (`ToolSandbox.confinementKey`), so a test reaches no server and
//  leaves nothing for the next run but in its own sandbox; it runs in one time zone and
//  one locale, whatever the machine's — Foundation's locale set by a library Semel ships
//  and inserts into the run (`ShippedBinary.testConditionsLibrary`); and the bundle's
//  tests run in their declared order.
//  What it cannot see, a test that reads the clock and passes only at some times, is the
//  verifying client's to find, by running the same bundle under shifted clocks and
//  comparing.

import Foundation
import SemelNodeKit
import SemelDatabaseModels

// MARK: - Configuration

struct TestBundleRunnerConfiguration {
    let toolDescriptor: ToolDescriptor

    init(properties: [String: String]) throws {
        var required = RequiredSettings(properties: properties, namespace: Self.settingNamespace)
        toolDescriptor = .init(required: &required, properties: properties)
        try required.check()
    }

    /// Pinned, like every Apple platform node's: under `apple.`.
    static let settingNamespace = "apple.testBundleRunner"
}

// MARK: - Node

public struct TestBundleRunner: Node {
    public static let kind: UInt = 51

    // MARK: Ports

    static let configuration = "configuration"
    /// The `.xctest` bundle as a tree, one wire, laid under the wire's key: `ModelsTests.xctest`.
    static let bundle = "bundle"
    /// What the tests read besides the bundle, each tree laid under its wire's key: a test
    /// that finds `testdata/` beside the path its source was compiled from reads it here.
    static let data = "data"
    /// A `TestSelection`: when wired, only its classes run, as the test walk admitted
    /// them; the rest of the bundle runs outside the graph, as a client action (B-172).
    static let classes = "classes"
    /// One line saying how many tests passed: the same on every run of the same tests.
    static let result = "result"
    /// What xctest printed, timings and all: a log, never part of the result.
    static let infoLog = "infoLog"

    /// The time zone and locale every run has. The machine's would be inputs nothing
    /// declares; these are constants. `LANG` and `LC_ALL` set the C library's locale only:
    /// Foundation's comes from the user's preferences, region and languages, which only the
    /// test-conditions library, inserted into the run, replaces with `SEMEL_LOCALE`. And
    /// Swift's hashing unseeded, so a `Set` or a `Dictionary` is iterated in one order on
    /// every run: seeded per process, the order is an input nothing declares, and the test
    /// walk counts iterating one as pure on the strength of this line. And one random seed:
    /// the library replaces every generator a test reaches with one seeded from it, so
    /// `UUID()`, `.random(in:)` and CryptoKit's keys give the same values in every run, and
    /// a result that depends on them is still a function of the inputs, the seed among them
    /// (the owner, 2026-12-03). Each test draws from a sequence of its own, from the seed and
    /// its name, so which classes the walk admits does not change what a test draws. And one moment the wall clock starts at, 2026-01-01T00:00:00Z,
    /// running on from there, so `Date()` reads the same day in every run (the owner,
    /// 2026-12-03: a fixed start, not a frozen clock, which would never reach a deadline).
    static let environment = ["TZ": "UTC", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "SEMEL_LOCALE": "en_US",
                              "SWIFT_DETERMINISTIC_HASHING": "1", "SEMEL_RANDOM_SEED": "1",
                              "SEMEL_CLOCK_START": "1767225600"]

    /// What the test-conditions library writes to stderr when it is in the process. macOS
    /// drops `DYLD_INSERT_LIBRARIES` without a word for a protected program and for one
    /// signed with the hardened runtime, so a run without this line ran in the user's
    /// locale, and is not a pass.
    static let conditionsActiveLine = "semel-test-conditions: active"

    /// A run's locale is fixed by the test-conditions library (B-172).
    /// 3: Swift's hashing is unseeded, and a run may take only the classes a walk admits.
    /// 4: random bytes come from one seed.
    /// 5: the wall clock starts at one moment.
    public static let implementationVersion = 5

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(bundle), .optional(data, .many), .optional(classes)],
        outputPorts: [result, infoLog]
    )

    // MARK: Processing

    /// The xctest binary behind the version the configuration names, the launcher it runs
    /// confined under and the library inserted into it, and the system's build, whose
    /// frameworks every test runs on.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        let shipped = [ToolSandbox.confinementCacheKeyMaterial, ShippedBinary.testConditionsLibrary.cacheKeyMaterial]
        let toolBinary = try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration)
        return appleToolCacheKeyMaterial(([toolBinary].compactMap { $0 } + shipped).joined(separator: "\n"))
    }

    /// A failed run belongs to the bundle.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.bundle]?.keys.min().map { .target(name: $0) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try TestBundleRunnerConfiguration(properties: [String: String](plainText: configurationText))

        let bundleWire = try input.onlyWire(onRequiredPort: Self.bundle)
        let bundleTree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try bundleWire.value.expectValue().resolveAsString())
        // With each file's mode: the bundle's executable is laid as one.
        let bundleFiles = bundleTree.entries.map { entry -> FileNameAndContent in
            let placed = entry.placed(under: Path(bundleWire.key))
            switch placed.content {
            case .file(let hash, let mode):
                return FileNameAndContent(filePath: placed.path, hash: hash, mode: mode)
            case .symbolicLink(let target):
                return FileNameAndContent(symbolicLinkAt: placed.path, target: target)
            }
        }
        let dataFiles = try TreeManifest.inputFiles(in: input, port: Self.data)

        var arguments = [bundleWire.key]
        var ofClasses = ""
        if let selectionWire = try input.onlyWire(onOptionalPort: Self.classes) {
            let selection: TestSelection = try TypeRegistry.decodeAndCast(encodedJSON: try selectionWire.value.expectValue().resolveAsString())
            // xctest with an empty selection runs every class, which is what was not admitted.
            guard !selection.classes.isEmpty else {
                let none = "\(bundleWire.key): no test class may run as a node (0 of \(selection.classesSeen) classes).\n"
                return .init(outputValues: [Self.result: .value(try none.intern()), Self.infoLog: .value(try "".intern())],
                             inputWireSpecs: [:])
            }
            arguments = ["-XCTest", selection.classes.joined(separator: ","), bundleWire.key]
            ofClasses = ", in \(selection.classes.count) of \(selection.classesSeen) classes"
        }

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace:  TestBundleRunnerConfiguration.settingNamespace)
        let conditions = [ToolSandbox.confinementKey: "true",
                          "DYLD_INSERT_LIBRARIES":   try ShippedBinary.testConditionsLibrary.requirePath()]
        let run = try tool.execute(arguments: arguments,
                                   environment: Self.environment.merging(conditions) { _, condition in condition },
                                   inputFiles: bundleFiles + dataFiles,
                                   expectedOutputFileNames: [])
        let log = run.infoOutput + run.errorOutput
        guard log.contains(Self.conditionsActiveLine) else {
            throw TestBundleRunnerError.conditionsNotApplied(bundle: bundleWire.key, log: log)
        }
        guard run.exitCode == 0, let passed = Self.testsPassed(in: log) else {
            let error = try run.failureDocument(tool: "xctest", subject: .target(name: bundleWire.key)).published()
            return .init(outputValues: [Self.result: error, Self.infoLog: .value(try log.intern())], inputWireSpecs: [:])
        }
        return .init(outputValues: [Self.result:  .value(try "\(bundleWire.key): \(passed) tests passed\(ofClasses).\n".intern()),
                                    Self.infoLog: .value(try log.intern())],
                     inputWireSpecs: [:])
    }

    /// How many tests the whole run executed, from xctest's last summary line —
    /// `Executed 1375 tests, with 0 failures (0 unexpected) in 23.0 (23.1) seconds` — when
    /// none failed; nil for a run with a failure or no summary.
    static func testsPassed(in log: String) -> Int? {
        let summaries = log.split(separator: "\n").filter { $0.contains("Executed ") && $0.contains(" test") }
        guard let last = summaries.last,
              let executed = last.range(of: "Executed "),
              let with = last.range(of: ", with ", range: executed.upperBound..<last.endIndex),
              last[with.upperBound...].hasPrefix("0 failures") else {
            return nil
        }
        let count = last[executed.upperBound..<with.lowerBound].split(separator: " ").first
        return count.flatMap { Int($0) }
    }
}

// MARK: - Errors

enum TestBundleRunnerError: Error, CustomStringConvertible {
    /// The test-conditions library did not say it was in the run, so the tests ran in the
    /// machine user's locale.
    case conditionsNotApplied(bundle: String, log: String)

    var description: String {
        switch self {
        case .conditionsNotApplied(let bundle, let log):
            return "\(bundle) ran without Semel's test-conditions library, so in this machine's locale "
                 + "(is xctest signed with the hardened runtime?); xctest said:\n\(log)"
        }
    }
}
