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
//  one locale, whatever the machine's; and the bundle's tests run in their declared order.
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

    /// 2: with `testClass`, one class is run (`-XCTest`) and named on the result line (B-172).
    public static let implementationVersion = 2

    /// The one test class a run runs, as XCTest names it — `SparkyKitTests.AppLockTests`,
    /// the module and the class — passed as `-XCTest`; without it the whole bundle runs.
    /// One node per class is what `SwiftFormulaConverter` emits (`TestClassLister`), so a
    /// class whose verdict changes, or that reads the environment, moves its own node and
    /// no other.
    static let testClassProperty = "testClass"

    // MARK: Ports

    static let configuration = "configuration"
    /// The `.xctest` bundle as a tree, one wire, laid under the wire's key: `SparkyKitTests.xctest`.
    static let bundle = "bundle"
    /// What the tests read besides the bundle, each tree laid under its wire's key: a test
    /// that finds `testdata/` beside the path its source was compiled from reads it here.
    static let data = "data"
    /// One line saying how many tests passed: the same on every run of the same tests.
    static let result = "result"
    /// What xctest printed, timings and all: a log, never part of the result.
    static let infoLog = "infoLog"

    /// The time zone and locale every run has. The machine's would be inputs nothing
    /// declares; these are constants.
    static let environment = ["TZ": "UTC", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]

    public var thisNode: NodeRecord

    public init(thisNode: NodeRecord) throws {
        self.thisNode = thisNode
    }

    public static let descriptor = NodeDescriptor(
        inputPorts: [.required(configuration), .required(bundle), .optional(data, .many)],
        outputPorts: [result, infoLog]
    )

    // MARK: Processing

    /// The xctest binary behind the version the configuration names, and the system's
    /// build, whose frameworks every test runs on.
    public func cacheKeyMaterial(input: ProcessInput) throws -> String? {
        appleToolCacheKeyMaterial(try toolBinaryCacheKeyMaterial(input: input, configurationPort: Self.configuration))
    }

    /// The class a run runs, when it runs one.
    var testClass: String? {
        thisNode.properties[Self.testClassProperty].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What a run is named by on its result line and its error: the bundle, and the class
    /// without its module when the run is one class's — `SparkyKitTests.xctest AppLockTests`.
    func runName(bundle: String) -> String {
        guard let testClass else {
            return bundle
        }
        let className = testClass.split(separator: ".").last.map(String.init) ?? testClass
        return "\(bundle) \(className)"
    }

    /// A failed run belongs to the bundle, or to the class it ran.
    public func errorSubject(input: ProcessInput?) -> ErrorDocument.Subject? {
        input?.inputValues[Self.bundle]?.keys.min().map { .target(name: runName(bundle: $0)) }
    }

    public func process(input: ProcessInput) throws -> ProcessOutput {
        let configurationText = try input.onlyWire(onRequiredPort: Self.configuration).value.expectValue().resolveAsString()
        let configuration = try TestBundleRunnerConfiguration(properties: [String: String](plainText: configurationText))

        let bundleWire = try input.onlyWire(onRequiredPort: Self.bundle)
        let bundleFiles = try Self.bundleFiles(bundleWire)
        let dataFiles = try TreeManifest.inputFiles(in: input, port: Self.data)

        let tool = try ToolRunnerRegistry.instance.tool(descriptor: configuration.toolDescriptor,
                                                        namespace:  TestBundleRunnerConfiguration.settingNamespace)
        let selection = testClass.map { ["-XCTest", $0] } ?? []
        let run = try tool.execute(arguments: selection + [bundleWire.key],
                                   environment: Self.environment.merging([ToolSandbox.confinementKey: "true"]) { _, confined in confined },
                                   inputFiles: bundleFiles + dataFiles,
                                   expectedOutputFileNames: [])
        let log = run.infoOutput + run.errorOutput
        guard run.exitCode == 0, let passed = Self.testsPassed(in: log) else {
            let error = try run.failureDocument(tool: "xctest", subject: .target(name: runName(bundle: bundleWire.key))).published()
            return .init(outputValues: [Self.result: error, Self.infoLog: .value(try log.intern())], inputWireSpecs: [:])
        }
        return .init(outputValues: [Self.result:  .value(try "\(runName(bundle: bundleWire.key)): \(passed) tests passed.\n".intern()),
                                    Self.infoLog: .value(try log.intern())],
                     inputWireSpecs: [:])
    }

    /// The `.xctest` tree on a `bundle` wire, laid under the wire's key, with each file's
    /// mode: the bundle's executable is laid as one.
    static func bundleFiles(_ bundleWire: (key: String, value: NodeValue)) throws -> [FileNameAndContent] {
        let bundleTree: TreeManifest = try TypeRegistry.decodeAndCast(encodedJSON: try bundleWire.value.expectValue().resolveAsString())
        return bundleTree.entries.map { entry -> FileNameAndContent in
            let placed = entry.placed(under: Path(bundleWire.key))
            switch placed.content {
            case .file(let hash, let mode):
                return FileNameAndContent(filePath: placed.path, hash: hash, mode: mode)
            case .symbolicLink(let target):
                return FileNameAndContent(symbolicLinkAt: placed.path, target: target)
            }
        }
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
